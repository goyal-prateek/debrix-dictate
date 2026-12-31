import Foundation
import OSLog

@MainActor
final class SessionController {
    private static let logger = Logger(subsystem: "local.dictation.macos", category: "Delivery")

    private struct Recognition {
        let transcriber: any Transcriber
        let language: String
    }

    private struct Session {
        let id = UUID()
        let rewriter: (any TranscriptRewriter)?
        let recognition: Recognition
        let held: Bool
    }

    private enum State {
        case idle
        case preparing(Session)
        case recording(Session)
        case processing(Session)
    }

    private let audio: any AudioCapture
    private var recognition: Recognition
    private var rewriter: (any TranscriptRewriter)?
    private let output: any TextOutput
    private let feedback: any SessionFeedback
    private let limit: Int

    private var state = State.idle
    private var task: Task<Void, Never>?
    private var result: String?
    private var status = DictationStatus()
    private var lastMeterSample = 0

    init(
        audio: any AudioCapture,
        transcriber: any Transcriber,
        language: String = "en",
        rewriter: (any TranscriptRewriter)? = nil,
        output: any TextOutput,
        feedback: any SessionFeedback,
        limit: Int = 60 * dictationSampleRate
    ) {
        self.audio = audio
        recognition = Recognition(transcriber: transcriber, language: language)
        self.rewriter = rewriter
        self.output = output
        self.feedback = feedback
        self.limit = limit
    }

    func setRewriter(_ rewriter: (any TranscriptRewriter)?) {
        self.rewriter = rewriter
    }

    func setTranscriber(_ transcriber: any Transcriber, language: String) {
        recognition = Recognition(transcriber: transcriber, language: language)
    }

    func toggle() {
        switch state {
        case .idle: start()
        case .preparing: cancel()
        case .recording: stop()
        case .processing: break
        }
    }

    func start() {
        start(held: false)
    }

    func beginHold() {
        start(held: true)
    }

    func endHold(cancelled: Bool = false) {
        switch state {
        case .preparing(let session) where session.held:
            cancel()
        case .recording(let session) where session.held:
            if cancelled { cancel() } else { stop(session.id) }
        default:
            break
        }
    }

    private func start(held: Bool) {
        guard case .idle = state else { return }
        output.cancelPendingInsertion()
        let session = Session(rewriter: rewriter, recognition: recognition, held: held)
        result = nil
        lastMeterSample = 0
        state = .preparing(session)
        show(.preparing, "Starting microphone…")

        task = Task { [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                try await audio.start(
                    limit: limit,
                    onReady: { [weak self] in self?.ready(session.id) },
                    onEnd: { [weak self] in self?.stop(session.id) },
                    onLevel: { [weak self, id = session.id] level in
                        Task { @MainActor [weak self] in self?.updateLevel(level, for: id) }
                    }
                )
            } catch {
                guard case .preparing(let current) = state, current.id == session.id else { return }
                audio.cancel()
                finish(error.localizedDescription)
            }
        }
    }

    func stop() {
        guard case .recording(let session) = state else { return }
        stop(session.id)
    }

    func cancel() {
        switch state {
        case .idle:
            output.cancelPendingInsertion()
            return
        case .preparing, .recording, .processing: break
        }
        audio.cancel()
        task?.cancel()
        finish("Cancelled")
    }

    func copyResult() {
        guard let result, case .idle = state else { return }
        output.cancelPendingInsertion()
        do {
            try output.copy(result)
            show(.idle, "Copied")
        } catch {
            show(.idle, error.localizedDescription)
        }
    }

    private func ready(_ id: UUID) {
        guard case .preparing(let session) = state, session.id == id else { return }
        state = .recording(session)
        show(.recording, "Recording…")
    }

    private func updateLevel(_ level: CaptureLevel, for id: UUID) {
        guard case .recording(let session) = state, session.id == id, level.sampleCount > lastMeterSample else { return }
        lastMeterSample = level.sampleCount
        status.level = level.amplitude
        feedback.show(status)
    }

    private func stop(_ id: UUID) {
        let session: Session
        switch state {
        case .preparing(let active), .recording(let active): session = active
        case .idle, .processing: return
        }
        guard session.id == id else { return }
        state = .processing(session)
        show(.processing, "Transcribing locally…")

        task = Task { [weak self] in
            guard let self, isProcessing(id) else { return }
            do {
                let samples = try await audio.stop()
                guard isProcessing(id) else { return }
                let transcription = try await session.recognition.transcriber.transcribe(
                    samples, language: session.recognition.language
                )
                let raw = transcription.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard isProcessing(id) else { return }
                guard !raw.isEmpty else {
                    Self.logger.notice("No speech detected")
                    finish("No speech detected")
                    return
                }

                let rewriter = transcription.language.lowercased() == "en" ? session.rewriter : nil
                var cleaned: String?
                if let rewriter {
                    show(.processing, "Cleaning up locally…")
                    let rewrite = try? await rewriter.rewrite(raw)
                    guard isProcessing(id) else { return }
                    switch rewrite {
                    case .text(let text):
                        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmed.isEmpty { cleaned = trimmed }
                    case .discard:
                        Self.logger.notice("Smart Dictation discarded the take")
                        finish("Dictation discarded")
                        return
                    case nil:
                        break
                    }
                }

                let text = cleaned ?? raw
                let cleanupFailed = rewriter != nil && cleaned == nil
                result = text
                let insertionMessage = cleanupFailed ? "Text inserted (raw transcript)" : "Text inserted"
                let delivery = try output.deliver(text, onDeferredInsertion: { [weak self] inserted in
                    Self.logger.notice("Deferred insertion requested: \(inserted, privacy: .public)")
                    self?.show(.idle, inserted ? insertionMessage : "Transcript ready")
                })
                Self.logger.notice("Dictation delivery: \(String(describing: delivery), privacy: .public)")
                switch delivery {
                case .insertionRequested: finish(insertionMessage)
                case .copyAvailable: finish("Couldn’t insert text. Copy Result is available.")
                case .copied: finish("Copied to clipboard")
                case .awaitingTextField: finish("Copied. Click a text field to insert it.")
                }
            } catch {
                guard isProcessing(id) else { return }
                finish(error.localizedDescription)
            }
        }
    }

    private func isProcessing(_ id: UUID) -> Bool {
        guard case .processing(let current) = state else { return false }
        return current.id == id && !Task.isCancelled
    }

    private func finish(_ message: String) {
        state = .idle
        task = nil
        show(.idle, message)
    }

    private func show(_ phase: DictationPhase, _ message: String) {
        status = DictationStatus(phase: phase, message: message, canCopy: result != nil)
        feedback.show(status)
    }
}
