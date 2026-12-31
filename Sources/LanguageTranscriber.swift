import Foundation

actor LanguageTranscriber: Transcriber {
    private static let lastLanguageKey = "LastSuccessfulDictationLanguage"
    private let catalog: LanguageCatalog
    private let files: LanguagePackFiles
    private let defaults: UserDefaults?
    private var lastLanguage: String
    private var detector: Detector?
    private var current: (url: URL, engine: TinyASRTranscriber)?

    init(catalog: LanguageCatalog, files: LanguagePackFiles, defaults: UserDefaults? = nil) {
        self.catalog = catalog
        self.files = files
        self.defaults = defaults
        lastLanguage = defaults?.string(forKey: Self.lastLanguageKey) ?? "en"
    }

    func preload(language: String) async throws {
        try Task.checkCancellation()
        if language == LanguageCatalog.automatic {
            _ = try languageDetector()
        } else {
            try await recognizer(for: language).preload()
        }
    }

    func transcribe(_ samples: [Float], language: String) async throws -> Transcription {
        try Task.checkCancellation()
        guard language == LanguageCatalog.automatic else {
            return try await recognize(samples, as: language)
        }

        let installed = Set(catalog.packs.filter(files.isInstalled).flatMap(\.codes))
        let available = installed.contains(lastLanguage) ? lastLanguage : "en"
        // The Hindi / Hinglish pack handles both Hindi and English in the same take.
        let fallback = installed.contains("hi") && (available == "en" || available == "hi") ? "hi" : available
        let detected = try languageDetector().detect(samples).flatMap { catalog.recognitionCode(for: $0) }
        let code = detected.flatMap { installed.contains($0) ? $0 : nil } ?? fallback
        let transcription = try await recognize(samples, as: code)
        if transcription.text.isEmpty, code != fallback {
            return try await recognize(samples, as: fallback)
        }
        return transcription
    }

    private func recognize(_ samples: [Float], as code: String) async throws -> Transcription {
        let transcription = try await recognizer(for: code).transcribe(samples, language: code)
        if !transcription.text.isEmpty, lastLanguage != code {
            lastLanguage = code
            defaults?.set(code, forKey: Self.lastLanguageKey)
        }
        return transcription
    }

    private func recognizer(for code: String) throws -> TinyASRTranscriber {
        guard let pack = catalog.packs(for: code).first(where: files.isInstalled) else {
            throw RecognitionError.missingPack(catalog.name(for: code))
        }
        let url = files.url(for: pack)
        if let current, current.url == url { return current.engine }
        let engine = TinyASRTranscriber(modelURL: url, vadURL: files.vadURL)
        current = (url, engine)
        return engine
    }

    private func languageDetector() throws -> Detector {
        if let detector { return detector }
        let model = try Detector(files: files)
        detector = model
        return model
    }

    private final class Detector {
        private let handle: OpaquePointer
        private let codes: [String]

        init(files: LanguagePackFiles) throws {
            guard let model = try? Data(contentsOf: files.detectorURL),
                  let vad = try? Data(contentsOf: files.vadURL),
                  let handle = model.withUnsafeBytes({ bytes in
                      tinylid_load(bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
                  })
            else { throw RecognitionError.detectorUnavailable }

            let status = vad.withUnsafeBytes { bytes in
                tinylid_set_vad(handle, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count)
            }
            guard status == 0 else {
                tinylid_free(handle)
                throw RecognitionError.detectorUnavailable
            }
            self.handle = handle
            codes = (0..<tinylid_num_languages(handle)).compactMap { index in
                tinylid_language(handle, index).map { String(cString: $0) }
            }
            tinylid_set_threads(handle, 4)
        }

        deinit { tinylid_free(handle) }

        func detect(_ samples: [Float]) throws -> String? {
            guard !samples.isEmpty else { return nil }
            var speech = [Float](repeating: 0, count: samples.count)
            let count = samples.withUnsafeBufferPointer { audio in
                speech.withUnsafeMutableBufferPointer { destination in
                    tinylid_speech(handle, audio.baseAddress, audio.count, destination.baseAddress)
                }
            }
            guard count >= 0 else { throw RecognitionError.detectorUnavailable }
            guard count > 0 else { return nil }
            try Task.checkCancellation()

            var scores = [Float](repeating: 0, count: codes.count)
            let status = speech.withUnsafeBufferPointer { audio in
                scores.withUnsafeMutableBufferPointer { result in
                    tinylid_predict_parallel(handle, audio.baseAddress, Int(count), UInt32(dictationSampleRate), 0, result.baseAddress)
                }
            }
            guard status == 0 else { throw RecognitionError.detectorUnavailable }
            let ranked = zip(codes, scores).sorted { $0.1 > $1.1 }
            guard let best = ranked.first, best.0 != "other", best.0 != "nospeech",
                  best.1 >= 0.40, best.1 - (ranked.dropFirst().first?.1 ?? 0) >= 0.12
            else { return nil }
            return best.0
        }
    }

    enum RecognitionError: LocalizedError {
        case detectorUnavailable
        case missingPack(String)

        var errorDescription: String? {
            switch self {
            case .detectorUnavailable: "Auto Detect is unavailable. Choose a language manually."
            case .missingPack(let name): "\(name) needs a download in Dictation Language."
            }
        }
    }
}
