import CryptoKit
import Foundation
import zlib

func matchesModelFile(_ file: URL, bytes: Int64, sha256: String) throws -> Bool {
    let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize
    guard size.map(Int64.init) == bytes else { return false }
    let input = try FileHandle(forReadingFrom: file)
    defer { try? input.close() }
    var hash = SHA256()
    while let data = try input.read(upToCount: 256 * 1024), !data.isEmpty {
        try Task.checkCancellation()
        hash.update(data: data)
    }
    return hash.finalize().map { String(format: "%02x", $0) }.joined() == sha256
}

struct LanguageCatalog: Decodable, Sendable {
    static let automatic = "auto"
    private static let indianLanguageCodes: Set<String> = [
        "as", "bn", "gu", "hi", "kn", "ml", "mr", "or", "pa", "ta", "te", "ur",
    ]

    struct Pack: Decodable, Identifiable, Sendable {
        let id: String
        let bytes: Int64
        let sha256: String
        let codes: [String]

        var bundled: Bool { id == "en-ru-uk" }
    }

    let revision: String
    let packs: [Pack]
    let names: [String: String]

    static let bundledOnly = LanguageCatalog(
        revision: "bundled",
        packs: [Pack(id: "en-ru-uk", bytes: 0, sha256: "", codes: ["en", "ru", "uk"])],
        names: [:]
    )

    static func load(from url: URL) throws -> LanguageCatalog {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func name(for code: String) -> String {
        if code == Self.automatic { return "Auto Detect" }
        return names[code] ?? Locale(identifier: "en").localizedString(forLanguageCode: code) ?? code
    }

    func isIndianLanguage(_ code: String) -> Bool {
        let base = code.split(whereSeparator: { $0 == "-" || $0 == "_" }).first
        return base.map { Self.indianLanguageCodes.contains(String($0)) } ?? false
    }

    func recognitionCode(for detected: String) -> String? {
        // Spoken language does not distinguish writing systems.
        let preferred = [
            "mr": "mr-Deva", "no": "no-Bokmål", "uz": "uz-Latn", "zh": "zh-Hans",
        ][detected.lowercased()] ?? detected
        return packs.lazy.flatMap(\.codes).first { $0.caseInsensitiveCompare(preferred) == .orderedSame }
    }

    func packs(for code: String) -> [Pack] {
        packs.filter { $0.codes.contains(code) }.sorted {
            if $0.bundled != $1.bundled { return $0.bundled }
            if $0.codes.count != $1.codes.count { return $0.codes.count < $1.codes.count }
            return $0.id < $1.id
        }
    }
}

struct LanguagePackFiles: Sendable {
    let resources: URL
    let downloads: URL

    var vadURL: URL { resources.appending(path: "silero_vad.onnx") }
    var detectorURL: URL { resources.appending(path: "tinylid.bin") }

    func url(for pack: LanguageCatalog.Pack) -> URL {
        (pack.bundled ? resources : downloads).appending(path: pack.id + ".tzf")
    }

    func isInstalled(_ pack: LanguageCatalog.Pack) -> Bool {
        FileManager.default.fileExists(atPath: url(for: pack).path)
    }
}

actor LanguagePackInstaller {
    private let revision: String
    private let directory: URL
    private let vadURL: URL

    init(revision: String, directory: URL, vadURL: URL) {
        self.revision = revision
        self.directory = directory
        self.vadURL = vadURL
    }

    func download(_ pack: LanguageCatalog.Pack) async throws -> URL {
        let repository = URL(string: "https://huggingface.co/TelegramMessenger/TinyASR/resolve/")!
        let url = repository.appending(path: revision).appending(path: "models")
            .appending(path: pack.id + ".tzf.gz")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 45
        configuration.timeoutIntervalForResource = 600
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        var request = URLRequest(url: url)
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        let (archive, response) = try await session.download(for: request)
        defer { try? FileManager.default.removeItem(at: archive) }
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw InstallError.response
        }
        return try await install(pack, from: archive)
    }

    func install(_ pack: LanguageCatalog.Pack, from archive: URL) async throws -> URL {
        try Self.verify(archive, matches: pack)
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appending(path: UUID().uuidString + ".partial")
        defer { try? files.removeItem(at: staging) }
        try Self.unpack(archive, to: staging)

        let engine = TinyASRTranscriber(modelURL: staging, vadURL: vadURL)
        let codes = try await engine.supportedLanguages().map { $0.lowercased() }
        guard Set(pack.codes.map { $0.lowercased() }).isSubset(of: Set(codes)) else {
            throw InstallError.unsupported
        }
        try Task.checkCancellation()
        let destination = directory.appending(path: pack.id + ".tzf")
        do {
            try files.moveItem(at: staging, to: destination)
        } catch CocoaError.fileWriteFileExists {
            // Another install already published this pinned pack.
        }
        return destination
    }

    private static func verify(_ archive: URL, matches pack: LanguageCatalog.Pack) throws {
        guard try matchesModelFile(archive, bytes: pack.bytes, sha256: pack.sha256) else {
            throw InstallError.archive
        }
    }

    private static func unpack(_ archive: URL, to staging: URL) throws {
        guard let input = gzopen(archive.path, "rb") else { throw InstallError.archive }
        defer { gzclose(input) }
        guard FileManager.default.createFile(atPath: staging.path, contents: nil) else {
            throw InstallError.storage
        }
        let output = try FileHandle(forWritingTo: staging)
        defer { try? output.close() }

        var buffer = Data(count: 256 * 1024)
        var bytesWritten = 0
        while true {
            try Task.checkCancellation()
            let count = buffer.withUnsafeMutableBytes { bytes in
                gzread(input, bytes.baseAddress, UInt32(bytes.count))
            }
            if count == 0, gzeof(input) != 0 { break }
            guard count > 0 else { throw InstallError.archive }
            bytesWritten += Int(count)
            guard bytesWritten <= 96 * 1024 * 1024 else { throw InstallError.archive }
            try output.write(contentsOf: buffer.prefix(Int(count)))
        }
        guard bytesWritten > 0 else { throw InstallError.archive }
        try output.synchronize()
    }

    enum InstallError: LocalizedError {
        case response, archive, storage, unsupported

        var errorDescription: String? {
            switch self {
            case .response: "The model server didn’t return the language pack. Try again."
            case .archive: "The download didn’t match the expected language pack. Try again."
            case .storage: "Debrix Dictate couldn’t save the language pack."
            case .unsupported: "The downloaded pack does not support the listed languages."
            }
        }
    }
}
