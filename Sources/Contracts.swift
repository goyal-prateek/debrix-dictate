import Foundation

let dictationSampleRate = 16_000

struct CaptureLevel: Sendable {
    let sampleCount: Int
    let amplitude: Float
}

@MainActor
protocol Trigger {
    func install(_ handler: @escaping @MainActor () -> Void) throws
    func uninstall()
}

@MainActor
protocol AudioCapture {
    func start(
        limit: Int,
        onReady: @escaping @MainActor () -> Void,
        onEnd: @escaping @MainActor () -> Void,
        onLevel: @escaping @Sendable (CaptureLevel) -> Void
    ) async throws
    func stop() async throws -> [Float]
    func cancel()
}

struct Transcription: Sendable {
    let text: String
    let language: String
}

protocol Transcriber: Sendable {
    func transcribe(_ samples: [Float], language: String) async throws -> Transcription
}

enum TranscriptRewrite: Sendable, Equatable {
    case text(String)
    case discard
}

protocol TranscriptRewriter: Sendable {
    func rewrite(_ transcript: String) async throws -> TranscriptRewrite
}

struct PassThroughRewriter: TranscriptRewriter {
    func rewrite(_ transcript: String) async throws -> TranscriptRewrite { .text(transcript) }
}

@MainActor
protocol DictationDestination {}

enum OutputResult {
    case pasteRequested
    case copyAvailable
}

@MainActor
protocol TextOutput {
    func currentDestination() -> (any DictationDestination)?
    func deliver(_ text: String, to destination: (any DictationDestination)?) throws -> OutputResult
    func copy(_ text: String) throws
}

enum DictationPhase {
    case idle, preparing, recording, processing
}

struct DictationStatus {
    var phase: DictationPhase = .idle
    var message = "Ready"
    var canCopy = false
    var level: Float = 0
}

@MainActor
protocol SessionFeedback {
    func show(_ status: DictationStatus)
}
