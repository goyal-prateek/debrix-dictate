import Darwin
import Foundation
import Observation

private actor SmartDictationDownload {
    private static let source = URL(string: "https://huggingface.co/Qwen/Qwen2.5-1.5B-Instruct-GGUF/resolve/91cad51170dc346986eccefdc2dd33a9da36ead9/qwen2.5-1.5b-instruct-q4_k_m.gguf")!
    private static let bytes: Int64 = 1_117_320_736
    private static let sha256 = "6a1a2eb6d15622bf3c96857206351ba97e1af16c30d7a74ee38970e434e9407e"

    func install(at destination: URL) async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 3_600
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        let (download, response) = try await session.download(from: Self.source)
        let files = FileManager.default
        defer { try? files.removeItem(at: download) }
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              try matchesModelFile(download, bytes: Self.bytes, sha256: Self.sha256) else {
            throw URLError(.cannotDecodeContentData)
        }

        let directory = destination.deletingLastPathComponent()
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let staging = directory.appending(path: UUID().uuidString + ".partial")
        defer { try? files.removeItem(at: staging) }
        try files.moveItem(at: download, to: staging)
        try Task.checkCancellation()
        guard rename(staging.path, destination.path) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}

@MainActor
@Observable
final class SmartDictation {
    enum Setup {
        case downloadNeeded, downloading, preparing, ready, failed
    }

    private static let preferenceKey = "SmartDictationEnabled"
    private let defaults: UserDefaults
    private let controller: SessionController
    private let modelURL: URL
    private let downloader = SmartDictationDownload()
    @ObservationIgnored private var setupTask: Task<Void, Never>?

    private(set) var enabled: Bool
    private(set) var setup: Setup = .downloadNeeded

    init(
        controller: SessionController,
        defaults: UserDefaults = .standard,
        modelURL: URL = URL.applicationSupportDirectory.appending(path: "Local Dictation/Smart Dictation/speech-edit.gguf")
    ) {
        self.defaults = defaults
        self.controller = controller
        self.modelURL = modelURL
        enabled = defaults.object(forKey: Self.preferenceKey) as? Bool ?? true
    }

    func start() {
        guard enabled, FileManager.default.isReadableFile(atPath: modelURL.path) else { return }
        prepare(download: false)
    }

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        defaults.set(enabled, forKey: Self.preferenceKey)
        stop()
        setup = .downloadNeeded
        start()
    }

    func download() {
        guard enabled, setupTask == nil else { return }
        prepare(download: true)
    }

    func stop() {
        setupTask?.cancel()
        setupTask = nil
        controller.setRewriter(nil)
    }

    private func prepare(download: Bool) {
        setup = download ? .downloading : .preparing
        setupTask = Task { [weak self] in
            guard let self else { return }
            do {
                if download {
                    try await downloader.install(at: modelURL)
                    try Task.checkCancellation()
                    setup = .preparing
                }
                let rewriter = QwenRewriter(modelURL: modelURL, mode: .smart)
                try await rewriter.preload()
                try Task.checkCancellation()
                controller.setRewriter(rewriter)
                setup = .ready
            } catch {
                guard !Task.isCancelled else { return }
                setup = .failed
            }
            setupTask = nil
        }
    }
}
