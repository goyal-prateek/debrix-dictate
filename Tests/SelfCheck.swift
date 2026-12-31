import Carbon
import CoreGraphics
import Foundation

@main
struct SelfCheck {
    @MainActor
    static func main() async throws {
        checkHoldShortcut()
        precondition(MacTextOutput.separate("Hello.", after: "।") == " Hello.")
        precondition(MacTextOutput.separate("नमस्ते।", after: ".") == " नमस्ते।")
        precondition(MacTextOutput.separate("Hello.", after: " ") == "Hello.")
        precondition(MacTextOutput.separate("Hello.", after: "\n") == "Hello.")
        precondition(MacTextOutput.separate("Hello.", after: nil) == "Hello.")
        precondition(MacTextOutput.separate("Hello.", after: "(") == "Hello.")
        precondition(MacTextOutput.separate(",", after: "o") == ",")
        let arguments = CommandLine.arguments
        let resources = URL(fileURLWithPath: arguments[1], isDirectory: true)
        let fixtures = arguments.dropFirst(3).first.map { URL(fileURLWithPath: $0, isDirectory: true) }
        let samples: [Float] = try fixtures.map { try loadSpeech("speech.pcm", from: $0) } ?? [1]
        let silenceSamples = [Float](repeating: 0, count: 32_000)
        let vad = resources.appendingPathComponent("silero_vad.onnx")
        let transcriber = TinyASRTranscriber(modelURL: resources.appendingPathComponent("en-ru-uk.tzf"), vadURL: vad)

        let transcript = "Please move the design review to Thursday at 2:30."
        let sessionTranscriber: any Transcriber
        if let fixtures {
            let result = try await transcriber.transcribe(samples, language: "en").text
            precondition(result == transcript, result)
            let startupSpeech = try loadSpeech("startup-speech.pcm", from: fixtures)
            let startupSamples = [Float](repeating: 0, count: 720 * dictationSampleRate / 1_000) + startupSpeech
            let startupTranscript = try await transcriber.transcribe(startupSamples, language: "en").text
            precondition(startupTranscript == "Send it to Maya, no, make that Louise.", startupTranscript)
            sessionTranscriber = transcriber
            print("TinyASR passed the speech and startup speech fixtures.")
        } else {
            sessionTranscriber = FixtureTranscriber(text: transcript)
        }
        let silence = try await transcriber.transcribe(silenceSamples, language: "en").text
        precondition(silence.isEmpty)
        let missing = TinyASRTranscriber(modelURL: resources.appendingPathComponent("missing.tzf"), vadURL: vad)
        do {
            _ = try await missing.transcribe(samples, language: "en")
            preconditionFailure("Missing model was accepted")
        } catch TinyASRError.modelUnavailable {}
        let corrupt = TinyASRTranscriber(modelURL: vad, vadURL: vad)
        do {
            _ = try await corrupt.transcribe(samples, language: "en")
            preconditionFailure("Corrupt model was accepted")
        } catch TinyASRError.modelUnavailable {}
        print("Bundled TinyASR passed silence and invalid-model checks.")

        let audio = FakeAudio(samples: samples)
        let output = FakeOutput()
        let feedback = FakeFeedback()
        let controller = SessionController(
            audio: audio, transcriber: sessionTranscriber, rewriter: PassThroughRewriter(), output: output, feedback: feedback
        )

        controller.start()
        await check { feedback.status.phase == .recording }
        audio.level?(CaptureLevel(sampleCount: dictationSampleRate / 10, amplitude: 0.5))
        await check { feedback.status.level == 0.5 }
        precondition(output.delivered.isEmpty)
        audio.end?()
        controller.stop()
        await check { feedback.status.phase == .idle }
        precondition(output.delivered == [transcript])
        precondition(feedback.status.level == 0)

        controller.start()
        await check { feedback.status.phase == .recording }
        controller.cancel()
        precondition(feedback.status.message == "Cancelled" && feedback.status.level == 0 && output.delivered.count == 1)

        audio.permissionDenied = true
        controller.start()
        await check { feedback.status.message == "Microphone denied" }
        precondition(output.delivered.count == 1)
        audio.permissionDenied = false

        audio.samples = silenceSamples
        controller.start()
        await check { feedback.status.phase == .recording }
        controller.stop()
        await check { feedback.status.message == "No speech detected" }
        precondition(output.delivered.count == 1)

        let gated = GatedTranscriber()
        let gatedController = SessionController(
            audio: audio, transcriber: gated, rewriter: PassThroughRewriter(), output: output, feedback: feedback
        )
        gatedController.start()
        await check { feedback.status.phase == .recording }
        gatedController.stop()
        await gated.waitUntilStarted()
        gatedController.cancel()
        await gated.complete("This cancelled result must never be delivered.")

        output.result = .awaitingTextField
        gatedController.start()
        await check { feedback.status.phase == .recording }
        gatedController.stop()
        await gated.waitUntilStarted()
        await gated.complete("Current result")
        await check { feedback.status.canCopy }
        precondition(feedback.status.message == "Copied. Click a text field to insert it.")
        output.completeDeferredInsertion(true)
        precondition(feedback.status.message == "Text inserted")
        gatedController.copyResult()
        precondition(output.delivered == [transcript, "Current result"])
        precondition(output.copied == ["Current result"])
        output.result = .awaitingTextField
        gatedController.start()
        await check { feedback.status.phase == .recording }
        gatedController.stop()
        await gated.waitUntilStarted()
        await gated.complete("Cancel this pending paste")
        await check { feedback.status.canCopy }
        precondition(output.deferredInsertion != nil)
        gatedController.start()
        precondition(output.deferredInsertion == nil)
        gatedController.cancel()
        print("Session passed recording meter, repeat-stop, automatic-stop, cancellation, permission denial, silence, copy, and deferred insertion checks.")

        audio.samples = samples
        output.result = .insertionRequested
        let beforeHold = output.delivered
        controller.beginHold()
        controller.endHold()
        precondition(feedback.status.message == "Cancelled" && output.delivered == beforeHold)
        controller.beginHold()
        await check { feedback.status.phase == .recording }
        precondition(output.delivered == beforeHold)
        controller.endHold()
        controller.endHold()
        await check { feedback.status.phase == .idle }
        precondition(output.delivered == beforeHold + [transcript])
        controller.beginHold()
        await check { feedback.status.phase == .recording }
        controller.endHold(cancelled: true)
        precondition(feedback.status.message == "Cancelled" && output.delivered == beforeHold + [transcript])
        print("Hold session passed early release, release-to-insert, repeat release, and interruption checks.")

        let cases: [(StubRewriter?, String, String)] = [
            (.cleaned, "Cleaned result", "Text inserted"),
            (.failed, transcript, "Text inserted (raw transcript)"),
            (.empty, transcript, "Text inserted (raw transcript)"),
            (nil, transcript, "Text inserted"),
        ]
        for (rewriter, expected, status) in cases {
            controller.setRewriter(rewriter)
            let priorCount = output.delivered.count
            controller.start()
            await check { feedback.status.phase == .recording }
            controller.stop()
            await check { feedback.status.phase == .idle }
            precondition(output.delivered.count == priorCount + 1)
            precondition(output.delivered.last == expected)
            precondition(feedback.status.message == status)
        }

        controller.setRewriter(StubRewriter.discarded)
        let priorDeliveries = output.delivered
        let priorCopies = output.copied
        controller.start()
        await check { feedback.status.phase == .recording }
        controller.stop()
        await check { feedback.status.phase == .idle }
        controller.copyResult()
        precondition(output.delivered == priorDeliveries && output.copied == priorCopies)
        precondition(!feedback.status.canCopy && feedback.status.message == "Dictation discarded")
        print("Rewrite routing passed success, failure, empty result, disabled, and discard checks.")

        let languageOutput = FakeOutput()
        let languageFeedback = FakeFeedback()
        let languageController = SessionController(
            audio: FakeAudio(samples: samples),
            transcriber: LanguageEcho(tag: "first"),
            language: "es",
            rewriter: StubRewriter.cleaned,
            output: languageOutput,
            feedback: languageFeedback
        )
        languageController.start()
        await check { languageFeedback.status.phase == .recording }
        languageController.setTranscriber(LanguageEcho(tag: "second"), language: "fr")
        languageController.stop()
        await check { languageFeedback.status.phase == .idle }
        precondition(languageOutput.delivered == ["first es"])
        languageController.start()
        await check { languageFeedback.status.phase == .recording }
        languageController.stop()
        await check { languageFeedback.status.phase == .idle }
        precondition(languageOutput.delivered == ["first es", "second fr"])
        print("Language and recognizer selection stayed fixed for each take.")

        guard let fixtures else { return }
        let catalog = try LanguageCatalog.load(from: URL(fileURLWithPath: arguments[2]))
        let testDirectory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let detector = LanguageTranscriber(
            catalog: catalog,
            files: LanguagePackFiles(resources: resources, downloads: testDirectory)
        )
        let english = try loadSpeech("auto-english.pcm", from: fixtures)
        let shortEnglish = Array(english.dropFirst(9_600).prefix(dictationSampleRate))
        let fallbackEnglish = try await detector.transcribe(shortEnglish, language: LanguageCatalog.automatic)
        precondition(fallbackEnglish.language == "en" && fallbackEnglish.text.lowercased().contains("updated report"))
        let detectedSilence = try await detector.transcribe(silenceSamples, language: LanguageCatalog.automatic)
        precondition(detectedSilence.text.isEmpty)
        let detectedEnglish = try await detector.transcribe(english, language: LanguageCatalog.automatic)
        precondition(detectedEnglish.language == "en" && detectedEnglish.text.lowercased().contains("updated report"))
        let hindi = try loadSpeech("auto-hindi.pcm", from: fixtures)
        do {
            _ = try await detector.transcribe(hindi, language: "hi")
            preconditionFailure("An explicit selection must still require its pack.")
        } catch LanguageTranscriber.RecognitionError.missingPack(let name) {
            precondition(name == "Hindi / Hinglish")
        }

        // TinyLID classified this English excerpt as Burmese before Auto Detect filtered installed packs.
        let misidentifiedEnglish = Array(english.dropFirst(33_600).prefix(12_800))
        let sequenceAudio = FakeAudio(samples: english)
        let sequenceOutput = FakeOutput()
        let sequenceFeedback = FakeFeedback()
        let sequenceController = SessionController(
            audio: sequenceAudio, transcriber: detector, language: LanguageCatalog.automatic,
            output: sequenceOutput, feedback: sequenceFeedback
        )
        sequenceController.toggle()
        await check { sequenceFeedback.status.phase == .recording }
        sequenceController.toggle()
        await check { sequenceFeedback.status.phase == .idle }
        sequenceController.beginHold()
        await check { sequenceFeedback.status.phase == .recording }
        sequenceController.endHold()
        await check { sequenceFeedback.status.phase == .idle }
        sequenceAudio.samples = misidentifiedEnglish
        sequenceController.beginHold()
        await check { sequenceFeedback.status.phase == .recording }
        sequenceController.endHold()
        await check { sequenceFeedback.status.phase == .idle }
        precondition(sequenceOutput.delivered.count == 3)
        precondition(sequenceOutput.delivered.last?.lowercased().contains("after the meeting") == true)
        print("Auto Detect delivered toggle, hold, hold offline even when the third take matched an uninstalled language.")
    }

    private static func loadSpeech(_ name: String, from directory: URL) throws -> [Float] {
        try Data(contentsOf: directory.appendingPathComponent(name))
            .withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    private static func checkHoldShortcut() {
        let fn = UInt16(kVK_Function)
        let control = UInt16(kVK_RightControl)
        let space = UInt16(kVK_Space)
        let letter = UInt16(kVK_ANSI_A)
        precondition(HoldShortcut.globe.filteredEventTypes == [.flagsChanged])
        let modifierOnly = HoldShortcut(keys: [.init(code: control, label: "Control")])!
        precondition(modifierOnly.filteredEventTypes.isEmpty)
        var globe = HoldShortcutState(shortcut: .globe)
        let globeDown = globe.update(key: fn, pressed: true)
        precondition(globeDown.event == .pressed && globeDown.consume)
        precondition(globe.update(key: fn, pressed: true).event == nil)
        let globeUp = globe.update(key: fn, pressed: false)
        precondition(globeUp.event == .released && globeUp.consume)
        precondition(globe.update(key: fn, pressed: true).event == .pressed)
        precondition(globe.update(key: letter, pressed: true).event == .cancelled)
        precondition(globe.update(key: letter, pressed: false).event == nil)
        precondition(globe.update(key: fn, pressed: false).event == nil)

        let chord = HoldShortcut(keys: [.init(code: control, label: "Control"), .init(code: space, label: "Space")])!
        precondition(chord.filteredEventTypes == [.flagsChanged, .keyDown, .keyUp])
        var hold = HoldShortcutState(shortcut: chord)
        precondition(hold.update(key: space, pressed: true).event == nil)
        precondition(hold.update(key: control, pressed: true).event == nil)
        precondition(hold.update(key: space, pressed: false).event == nil)
        let chordDown = hold.update(key: space, pressed: true)
        precondition(chordDown.event == .pressed && chordDown.consume)
        precondition(hold.update(key: control, pressed: false).event == .released)
        let chordUp = hold.update(key: space, pressed: false)
        precondition(chordUp.event == nil && chordUp.consume)
        print("Globe and two-key hold shortcut checks passed.")
    }

    @MainActor
    private static func check(_ condition: () -> Bool) async {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            precondition(ContinuousClock.now < deadline, "Session check timed out")
            try? await Task.sleep(for: .milliseconds(5))
        }
    }
}

private enum StubRewriter: TranscriptRewriter {
    case cleaned, failed, empty, discarded

    func rewrite(_ transcript: String) async throws -> TranscriptRewrite {
        switch self {
        case .cleaned: return .text("Cleaned result")
        case .failed: throw CocoaError(.fileReadNoSuchFile)
        case .empty: return .text(" \n")
        case .discarded: return .discard
        }
    }
}

private struct FixtureTranscriber: Transcriber {
    let text: String

    func transcribe(_ samples: [Float], language: String) async throws -> Transcription {
        Transcription(text: samples.first == 1 ? text : "", language: language)
    }
}

private struct LanguageEcho: Transcriber {
    let tag: String

    func transcribe(_ samples: [Float], language: String) async throws -> Transcription {
        Transcription(text: "\(tag) \(language)", language: language)
    }
}

@MainActor
private final class FakeAudio: AudioCapture {
    var samples: [Float]
    var permissionDenied = false
    var end: (@MainActor () -> Void)?
    var level: (@Sendable (CaptureLevel) -> Void)?

    init(samples: [Float]) { self.samples = samples }

    func start(
        limit: Int,
        onReady: @escaping @MainActor () -> Void,
        onEnd: @escaping @MainActor () -> Void,
        onLevel: @escaping @Sendable (CaptureLevel) -> Void
    ) async throws {
        if permissionDenied { throw PermissionDenied() }
        end = onEnd
        level = onLevel
        onReady()
    }

    func stop() async throws -> [Float] {
        cancel()
        return samples
    }

    func cancel() {
        end = nil
        level = nil
    }

    private struct PermissionDenied: LocalizedError {
        var errorDescription: String? { "Microphone denied" }
    }
}

@MainActor
private final class FakeOutput: TextOutput {
    var delivered: [String] = []
    var copied: [String] = []
    var result: OutputResult = .insertionRequested

    private(set) var deferredInsertion: (@MainActor (Bool) -> Void)?

    func deliver(_ text: String, onDeferredInsertion: @escaping @MainActor (Bool) -> Void) throws -> OutputResult {
        delivered.append(text)
        if result == .awaitingTextField { deferredInsertion = onDeferredInsertion }
        return result
    }

    func cancelPendingInsertion() { deferredInsertion = nil }

    func completeDeferredInsertion(_ pasted: Bool) {
        let complete = deferredInsertion
        cancelPendingInsertion()
        complete?(pasted)
    }

    func copy(_ text: String) throws { copied.append(text) }
}

@MainActor
private final class FakeFeedback: SessionFeedback {
    var status = DictationStatus()
    func show(_ status: DictationStatus) { self.status = status }
}

private actor GatedTranscriber: Transcriber {
    var completion: CheckedContinuation<String, Never>?

    func transcribe(_ samples: [Float], language: String) async throws -> Transcription {
        let text = await withCheckedContinuation { completion = $0 }
        return Transcription(text: text, language: language)
    }

    func waitUntilStarted() async {
        let deadline = ContinuousClock.now + .seconds(5)
        while completion == nil {
            precondition(ContinuousClock.now < deadline, "Transcriber check timed out")
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    func complete(_ text: String) {
        completion?.resume(returning: text)
        completion = nil
    }
}
