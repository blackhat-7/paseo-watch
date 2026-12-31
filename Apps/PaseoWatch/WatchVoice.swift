import AVFoundation
import PaseoWatchCore
import SwiftUI
import WatchKit

@MainActor @Observable
final class WatchVoice {
    enum Phase: Equatable {
        case idle, preparing, listening, transcribing, interpreting, sending(String), failed(String)
    }

    private(set) var phase = Phase.idle
    @ObservationIgnored private var handoff: VoiceHandoff?
    @ObservationIgnored private var waiting: VoicePlan?
    @ObservationIgnored private var leftWhileProcessing = false
    @ObservationIgnored private var requestingPermission = false
    private(set) var level = 0.0
    private(set) var pauseProgress: Double?
    let display = VoiceDisplay()
    @ObservationIgnored private var speech = SpeechWindow()
    @ObservationIgnored private var capture: VoiceTrace?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var speaker: AVSpeechSynthesizer?

    var busy: Bool {
        switch phase {
        case .idle, .failed: false
        default: true
        }
    }

    func setAwake(_ awake: Bool, reason: VoiceTrace.Event) {
        guard display.awake != awake else { return }
        display.setAwake(awake)
        if !awake {
            speaker?.stopSpeaking(at: .immediate)
            if !requestingPermission && !speech.detectedSpeech { cancel(reason) }
        }
        if busy && speech.detectedSpeech { capture?.mark(awake ? .wristUp : .wristDown) }
    }

    func finish() {
        guard phase == .listening, display.awake, speech.detectedSpeech else { return }
        capture?.mark(.finishTapped)
        speech.finish()
    }

    func cancel(_ reason: VoiceTrace.Event = .cancelled) {
        if phase == .interpreting && (reason == .background || (reason == .navigation && leftWhileProcessing)) {
            if !leftWhileProcessing { capture?.mark(.background) }
            leftWhileProcessing = true
            // The upload is read-only. A late response may be saved but must
            // never trigger a submission from a previous foreground session.
            guard let waiting, let capture else { return }
            handoff?.finish(capture, saving: waiting)
        } else if busy {
            capture?.mark(reason)
            if let capture { handoff?.finish(capture) }
        }
        handoff = nil
        waiting = nil
        capture = nil
        task?.cancel()
        task = nil
        requestingPermission = false
        speaker?.stopSpeaking(at: .immediate)
        phase = .idle
    }

    func speak(_ text: String, trace: VoiceTrace?) {
        guard !busy, !text.isEmpty, WKApplication.shared().applicationState == .active else {
            trace?.mark(.speechSkipped)
            return
        }
        if speaker == nil {
            speaker = AVSpeechSynthesizer()
            speaker?.usesApplicationAudioSession = false
        }
        speaker?.stopSpeaking(at: .immediate)
        let utterance = AVSpeechUtterance(string: String(text.prefix(280)))
        utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        speaker?.speak(utterance)
        trace?.mark(.speechQueued)
    }

    func listen(on stores: [PaseoWatchStore], source: VoiceTrace.Event = .tapped,
                trace: VoiceTrace = VoiceTrace(), handoff: VoiceHandoff? = nil,
                receive: @escaping (String, VoiceTrace, VoicePlan?) -> Void) {
        guard !busy, display.awake else { trace.mark(.skipped); return }
        cancel()
        self.handoff = handoff
        handoff?.begin(trace)
        leftWhileProcessing = false
        speech = SpeechWindow()
        pauseProgress = nil
        trace.mark(source)
        capture = trace
        phase = .preparing
        task = Task {
            defer {
                handoff?.finish(trace)
                if !Task.isCancelled {
                    self.handoff = nil
                    task = nil
                    waiting = nil
                    capture = nil
                }
            }
            do {
                guard try await authorize() else {
                    trace.mark(.permissionDenied)
                    phase = .failed("Allow the mic in Settings")
                    return
                }
                guard let audio = try await record(trace, stores: stores) else {
                    phase = .idle
                    return
                }
                try Task.checkCancellation()
                phase = .transcribing
                guard let host = stores.first(where: \.isConnected) else {
                    trace.mark(.offline)
                    throw VoiceFailure("No computer online")
                }
                if source == .reply || source == .detail {
                    let text = try await VoiceTrace.$current.withValue(trace) {
                        try await host.transcribe(audio, format: .aac)
                    }
                    try Task.checkCancellation()
                    guard !text.isEmpty, VoiceDecision(text) != .decline else {
                        trace.mark(text.isEmpty ? .emptyTranscript : .declined)
                        phase = .idle
                        return
                    }
                    if source == .reply {
                        try await display.preview(for: .milliseconds(1600)) {
                            trace.mark(.preview)
                            phase = .sending(text)
                        }
                    } else {
                        try await display.waitUntilAwake()
                    }
                    try Task.checkCancellation()
                    phase = .idle
                    guard WKApplication.shared().applicationState == .active else { trace.mark(.inactive); return }
                    receive(text, trace, nil)
                    return
                }

                phase = .interpreting
                let plan = try await VoiceTrace.$current.withValue(trace) {
                    try await VoiceChats(stores: stores).prepareRecording(audio, on: host)
                }
                try Task.checkCancellation()
                guard let plan, handoff?.processing == trace else { phase = .idle; return }
                trace.mark(.prepared)
                if !leftWhileProcessing {
                    waiting = plan
                    if !display.awake { trace.mark(.waitingForWake) }
                    try await display.waitUntilAwake()
                }
                try Task.checkCancellation()
                phase = .idle
                if leftWhileProcessing || WKApplication.shared().applicationState != .active {
                    handoff?.finish(trace, saving: plan)
                    return
                }
                if handoff?.processing == trace { receive(plan.text, trace, plan) }
            } catch {
                if !Task.isCancelled {
                    if phase == .transcribing || phase == .interpreting { trace.mark(.failed) }
                    else if error is CancellationError { trace.mark(.inactive) }
                    else { trace.mark(.captureFailed, code: (error as NSError).code) }
                    phase = .failed((error as? VoiceFailure)?.errorDescription ?? "Mic unavailable. Try again.")
                }
            }
        }
    }

    private func authorize() async throws -> Bool {
        if AVAudioApplication.shared.recordPermission == .undetermined {
            capture?.mark(.permissionPrompt)
            requestingPermission = true
            _ = await AVAudioApplication.requestRecordPermission()
            try Task.checkCancellation()
            requestingPermission = false
            // The permission callback may precede activation by a frame.
            for _ in 0..<20 where WKApplication.shared().applicationState == .inactive {
                try await Task.sleep(for: .milliseconds(50))
            }
        }
        try Task.checkCancellation()
        guard display.awake, WKApplication.shared().applicationState == .active else { throw CancellationError() }
        return AVAudioApplication.shared.recordPermission == .granted
    }

    private func record(_ trace: VoiceTrace, stores: [PaseoWatchStore]) async throws -> Data? {
        trace.mark(.audioSession)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.record)
        try? session.setAllowHapticsAndSystemSoundsDuringRecording(true)
        try session.setActive(true)
        defer { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".aac")
        defer { try? FileManager.default.removeItem(at: url) }
        trace.mark(.recorder)
        let recorder = try AVAudioRecorder(url: url, settings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000,
            AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32000
        ])
        recorder.isMeteringEnabled = true
        guard recorder.record(forDuration: 46) else { throw VoiceFailure("Mic unavailable. Try again.") }
        defer { recorder.stop() }
        phase = .listening
        trace.mark(.listening)
        level = 0
        WKInterfaceDevice.current().play(.click)
        while recorder.isRecording {
            try await Task.sleep(for: .milliseconds(60))
            let state = WKApplication.shared().applicationState
            guard recorder.isRecording, state != .background,
                  speech.canRecord(awake: display.awake && state == .active) else { break }
            recorder.updateMeters()
            let power = recorder.averagePower(forChannel: 0)
            let signal = min(1, max(0, (Double(power) + 48) / 34))
            level += (signal - level) * (signal > level ? 0.75 : 0.30)
            let detected = speech.detectedSpeech
            let result = speech.observe(power: power, at: recorder.currentTime)
            pauseProgress = speech.pauseProgress
            if !detected && speech.detectedSpeech {
                trace.mark(.speechDetected)
                if let host = stores.first(where: \.isConnected) {
                    Task {
                        await VoiceTrace.$current.withValue(trace) { await host.prepareTranscription() }
                    }
                }
            }
            switch result {
            case .listening: continue
            case .silent:
                trace.mark(.silence)
                return nil
            case .tooLong:
                trace.mark(.tooLong)
                throw VoiceFailure("Try a shorter request")
            case .finished:
                recorder.stop()
                let data = try Data(contentsOf: url)
                trace.mark(.captured)
                return data
            }
        }
        trace.mark(WKApplication.shared().applicationState == .active ? .interrupted : .inactive)
        return nil
    }
}

struct VoiceButton: View {
    let voice: WatchVoice
    let title: String
    var prominent = false
    let start: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var label: String {
        switch voice.phase {
        case .idle: title
        case .preparing: "Getting ready"
        case .listening: "Listening"
        case .transcribing: "Transcribing"
        case .interpreting: "Processing…"
        case .sending(let text): text
        case .failed(let error): error
        }
    }

    private var mode: VoiceOrb.Mode { voice.busy ? .thinking : .rest }

    var body: some View {
        if voice.phase == .listening {
            recording
        } else {
            action
        }
    }

    private var recording: some View {
        let pause = voice.pauseProgress ?? 0
        let side: CGFloat = prominent ? 104 : 40
        let active = voice.pauseProgress != nil
        return VStack(spacing: -2) {
            HStack(spacing: 0) {
                Button { voice.cancel() } label: {
                    Image(systemName: "xmark.circle.fill")
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(.secondary)
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Cancel recording")

                VoiceOrb(mode: .listening, level: reduceMotion ? 0 : voice.level)
                    .frame(maxWidth: side, maxHeight: side)
                    .overlay {
                        if pause > 0.15 {
                            Circle()
                                .trim(from: 0, to: (pause - 0.15) / 0.85)
                                .stroke(.mint, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                                .rotationEffect(.degrees(-90))
                                .padding(2)
                                .accessibilityHidden(true)
                        }
                    }
                    .frame(maxWidth: .infinity)

                Button { voice.finish() } label: {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.mint)
                        .frame(width: 38, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Finish speaking")
                .disabled(!active)
                .opacity(active ? 1 : 0.24)
            }
            .frame(height: max(44, side))
            .buttonStyle(.plain)
            .font(.title3)
            if prominent {
                Text(pause > 0.3 ? "Still listening" : "Listening")
                    .font(.system(.footnote, design: .rounded, weight: .semibold))
            }
        }
    }

    private var action: some View {
        let expanded = prominent && voice.busy
        return Button {
            if voice.busy { voice.cancel() } else { start() }
        } label: {
            Group {
                if expanded {
                    VStack(spacing: -3) {
                        VoiceOrb(mode: mode, level: reduceMotion ? 0 : voice.level)
                            .frame(width: 104, height: 104)
                        Text(label).foregroundStyle(.primary)
                    }
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .leading) {
                        Image(systemName: "xmark.circle.fill")
                            .font(.title3).symbolRenderingMode(.hierarchical)
                            .foregroundStyle(.secondary)
                    }
                } else {
                    HStack(spacing: 4) {
                        if voice.busy { Image(systemName: "xmark").font(.caption.bold()).foregroundStyle(.secondary) }
                        VoiceOrb(mode: mode, level: reduceMotion ? 0 : voice.level)
                            .frame(width: prominent || voice.busy ? 32 : 24, height: 32)
                        Text(verbatim: label)
                            .multilineTextAlignment(.leading).lineLimit(2).minimumScaleFactor(0.8)
                    }
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: 40)
                    .background(.linearGradient(colors: [.cyan.opacity(0.16), .indigo.opacity(0.18)],
                                                startPoint: .leading, endPoint: .trailing), in: Capsule())
                }
            }
            .font(.system(.footnote, design: .rounded, weight: .semibold))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: expanded)
        .accessibilityLabel(voice.busy ? "\(label). Cancel" : label)
        .privacySensitive()
    }
}

// A dimmed frontmost app can finish an existing utterance. Explicit navigation
// cancels capture. Leaving the app can save a read-only result for review.
private struct VoiceLifecycle: ViewModifier {
    @Environment(\.scenePhase) private var phase
    @Environment(\.isLuminanceReduced) private var dimmed
    let voice: WatchVoice
    let onLeave: (VoiceTrace.Event) -> Void

    func body(content: Content) -> some View {
        content
            .onAppear {
                // The view can reappear after a system sheet without a phase change.
                voice.setAwake(phase == .active && !dimmed, reason: dimmed ? .dimmed : .inactive)
            }
            .onChange(of: phase == .active && !dimmed) { _, awake in
                voice.setAwake(awake, reason: dimmed ? .dimmed : .inactive)
            }
            .onChange(of: phase) { _, next in
                if next == .background { leave(.background) }
            }
            .onDisappear {
                let state = WKApplication.shared().applicationState
                if phase == .background || state == .background {
                    leave(.background)
                } else if dimmed || phase == .inactive || state == .inactive {
                    voice.setAwake(false, reason: dimmed ? .dimmed : .inactive)
                } else {
                    leave(.navigation)
                }
            }
    }

    private func leave(_ reason: VoiceTrace.Event) {
        voice.cancel(reason)
        onLeave(reason)
    }
}

extension View {
    func voiceLifecycle(_ voice: WatchVoice, onLeave: @escaping (VoiceTrace.Event) -> Void = { _ in }) -> some View {
        modifier(VoiceLifecycle(voice: voice, onLeave: onLeave))
    }

    @ViewBuilder
    func cancelVoiceOnScroll(_ voice: WatchVoice) -> some View {
        if #available(watchOS 11, *) {
            onScrollPhaseChange { _, phase in
                if phase == .interacting { voice.cancel(.scroll) }
            }
        } else { self }
    }
}
