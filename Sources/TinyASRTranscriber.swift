import Foundation

actor TinyASRTranscriber: Transcriber {
    private let modelURL: URL
    private let vadURL: URL
    private var loadedModel: Model?

    init(modelURL: URL, vadURL: URL) {
        self.modelURL = modelURL
        self.vadURL = vadURL
    }

    func preload() throws {
        try Task.checkCancellation()
        if loadedModel == nil {
            loadedModel = try Model(modelURL: modelURL, vadURL: vadURL)
        }
    }

    func supportedLanguages() throws -> [String] {
        try preload()
        guard let model = loadedModel else { throw TinyASRError.modelUnavailable }
        return (0..<tinyasr_lang_count(model.handle)).compactMap { index in
            tinyasr_lang(model.handle, index).map { String(cString: $0) }
        }
    }

    func transcribe(_ samples: [Float], language: String) throws -> Transcription {
        try Task.checkCancellation()
        guard !samples.isEmpty else { return Transcription(text: "", language: language) }
        try preload()
        guard let model = loadedModel else { throw TinyASRError.modelUnavailable }

        var error = [CChar](repeating: 0, count: 512)
        guard let file = tinyasr_file_new(model.handle, language, 4, &error, error.count) else {
            throw TinyASRError.invalidLanguage(language)
        }
        defer { tinyasr_file_free(file) }

        // Decoding a partial file can advance past speech that VAD has not detected yet.
        samples.withUnsafeBufferPointer { buffer in
            tinyasr_file_push(file, buffer.baseAddress, buffer.count)
        }
        try Task.checkCancellation()
        tinyasr_file_finish(file)

        let decoder = JSONDecoder()
        var text = ""
        while let json = tinyasr_file_next(file) {
            try Task.checkCancellation()
            let data = Data(String(cString: json).utf8)
            for word in try decoder.decode([Word].self, from: data) {
                if !text.isEmpty && word.join != true { text.append(" ") }
                text.append(word.text)
            }
        }
        try Task.checkCancellation()
        let resolved = tinyasr_file_lang(file).map { String(cString: $0) } ?? language
        return Transcription(text: text, language: resolved)
    }

    private struct Word: Decodable, Sendable {
        let text: String
        let join: Bool?
    }

    private final class Model {
        let handle: OpaquePointer

        init(modelURL: URL, vadURL: URL) throws {
            var error = [CChar](repeating: 0, count: 512)
            guard let handle = tinyasr_load_file(modelURL.path, vadURL.path, &error, error.count) else {
                throw TinyASRError.modelUnavailable
            }
            guard tinyasr_version() == 10 else {
                tinyasr_free(handle)
                throw TinyASRError.modelUnavailable
            }
            self.handle = handle
            tinyasr_set_threads(handle, 4)
        }

        deinit {
            tinyasr_free(handle)
        }
    }
}

enum TinyASRError: LocalizedError {
    case modelUnavailable
    case invalidLanguage(String)

    var errorDescription: String? {
        switch self {
        case .modelUnavailable: "TinyASR could not load its bundled models. Reinstall Local Dictation."
        case .invalidLanguage(let language): "TinyASR could not start transcription for \(language)."
        }
    }
}
