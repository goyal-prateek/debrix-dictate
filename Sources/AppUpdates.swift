import AppKit
import Foundation
import Observation
import ServiceManagement

@MainActor
@Observable
final class LoginStartup {
    private let service = SMAppService.mainApp
    private(set) var status = SMAppService.Status.notRegistered
    private(set) var error: String?

    var enabled: Bool { status == .enabled || status == .requiresApproval }

    func refresh() {
        status = service.status
    }

    func setEnabled(_ enabled: Bool) {
        error = nil
        do {
            if enabled {
                try service.register()
            } else {
                try service.unregister()
            }
        } catch {
            self.error = error.localizedDescription
        }
        refresh()
    }
}

struct UpdateVersion: Comparable, Decodable {
    let major: Int
    let minor: Int
    let patch: Int

    init?(_ value: String) {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false).compactMap { Int($0) }
        guard parts.count == 3, parts.allSatisfy({ $0 >= 0 }),
              parts.map(String.init).joined(separator: ".") == value
        else { return nil }
        (major, minor, patch) = (parts[0], parts[1], parts[2])
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let tag = try container.decode(String.self)
        guard tag.hasPrefix("v"), let version = Self(String(tag.dropFirst())) else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Expected a release tag such as v1.7.0")
        }
        self = version
    }

    var label: String { "\(major).\(minor).\(patch)" }

    static func < (left: Self, right: Self) -> Bool {
        (left.major, left.minor, left.patch) < (right.major, right.minor, right.patch)
    }
}

@MainActor
@Observable
final class AppUpdates {
    private struct Release: Decodable {
        let tag_name: UpdateVersion
    }

    private static let automaticKey = "AutomaticallyCheckForUpdates"
    private static let lastCheckKey = "LastSuccessfulUpdateCheck"
    private static let latestVersionKey = "LatestCheckedUpdateVersion"
    private static let interval: TimeInterval = 24 * 60 * 60
    private static let formula = "goyal-prateek/tap/debrix-dictate"
    private static let releaseURL = URL(string: "https://api.github.com/repos/goyal-prateek/debrix-dictate/releases/latest")!
    private static let homebrewPage = URL(string: "https://github.com/goyal-prateek/homebrew-tap#debrix-dictate")!

    private(set) var automaticallyChecks = UserDefaults.standard.object(forKey: automaticKey) as? Bool ?? true
    private(set) var available: UpdateVersion?
    private(set) var checking = false
    private(set) var installing = false
    private(set) var message: String?
    @ObservationIgnored private var automaticTask: Task<Void, Never>?
    @ObservationIgnored private var checkTask: Task<Void, Never>?

    init() {
        if let installed = Self.installedVersion,
           let version = UserDefaults.standard.string(forKey: Self.latestVersionKey).flatMap(UpdateVersion.init),
           installed < version {
            available = version
            message = "Version \(version.label) is available."
        }
    }

    private static var installedVersion: UpdateVersion? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(UpdateVersion.init)
    }

    private var homebrewBin: URL {
        let configuredPrefix = Bundle.main.object(forInfoDictionaryKey: "DebrixHomebrewPrefix") as? String
        let prefix = configuredPrefix.flatMap { $0.hasPrefix("/") ? $0 : nil } ?? "/opt/homebrew"
        return URL(fileURLWithPath: prefix).appending(path: "bin")
    }

    var canInstall: Bool {
        ["brew", "debrix-dictate"].allSatisfy {
            FileManager.default.isExecutableFile(atPath: homebrewBin.appending(path: $0).path)
        }
    }

    func setAutomatic(_ enabled: Bool) {
        automaticallyChecks = enabled
        UserDefaults.standard.set(enabled, forKey: Self.automaticKey)
        schedule()
    }

    func schedule() {
        automaticTask?.cancel()
        guard automaticallyChecks else { return }
        automaticTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.checkIfDue()
                try? await Task.sleep(for: .seconds(3_600))
            }
        }
    }

    private func checkIfDue() {
        if let last = UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date,
           abs(last.timeIntervalSinceNow) < Self.interval { return }
        check(manual: false)
    }

    func check(manual: Bool = true) {
        guard !checking, !installing else { return }
        checking = true
        if manual { message = nil }
        checkTask = Task { [weak self] in
            guard let self else { return }
            defer { checking = false }
            do {
                let request = URLRequest(url: Self.releaseURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200,
                      let installed = Self.installedVersion
                else { throw UpdateError.checkFailed }
                let release = try JSONDecoder().decode(Release.self, from: data)
                guard !Task.isCancelled else { return }
                available = installed < release.tag_name ? release.tag_name : nil
                UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
                UserDefaults.standard.set(release.tag_name.label, forKey: Self.latestVersionKey)
                if manual || available != nil {
                    message = available.map { "Version \($0.label) is available." } ?? "You’re up to date."
                }
            } catch {
                if manual && !Task.isCancelled { message = "Couldn’t check for updates. Try again when you’re online." }
            }
        }
    }

    func install(canRelaunch: @escaping @MainActor () -> Bool) {
        guard let available, !installing, !checking else { return }
        guard canInstall else {
            NSWorkspace.shared.open(Self.homebrewPage)
            return
        }

        installing = true
        message = "Installing version \(available.label) with Homebrew…"
        let brew = homebrewBin.appending(path: "brew")
        let installer = homebrewBin.appending(path: "debrix-dictate")
        let appDirectory = Bundle.main.bundleURL.deletingLastPathComponent().path
        Task {
            defer { installing = false }
            do {
                try await Self.run(brew, ["update"])
                try await Self.run(brew, ["upgrade", "--formula", Self.formula], allowAlreadyInstalled: true)
                guard canRelaunch() else {
                    message = "Homebrew prepared the update. Finish dictating, then install it."
                    return
                }
                try await Self.run(installer, ["--install-only", "--app-dir", appDirectory, "--minimum-version", available.label])
                guard canRelaunch() else {
                    message = "Update installed. Reopen Debrix Dictate after you finish dictating."
                    return
                }
                let relaunch = Process()
                relaunch.executableURL = installer
                relaunch.arguments = ["--app-dir", appDirectory, "--wait-for", String(getpid())]
                try relaunch.run()
                NSApplication.shared.terminate(nil)
            } catch {
                message = error.localizedDescription
            }
        }
    }

    private nonisolated static func run(_ executable: URL, _ arguments: [String], allowAlreadyInstalled: Bool = false) async throws {
        try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus != 0 else { return }
            let detail = String(decoding: data, as: UTF8.self)
            if allowAlreadyInstalled, detail.contains("already installed") { return }
            throw UpdateError.commandFailed(
                executable.lastPathComponent,
                detail.split(whereSeparator: \.isNewline).last.map(String.init) ?? "Exit code \(process.terminationStatus)"
            )
        }.value
    }

    private enum UpdateError: LocalizedError {
        case checkFailed
        case commandFailed(String, String)

        var errorDescription: String? {
            switch self {
            case .checkFailed: "Couldn’t check for updates."
            case let .commandFailed(command, detail): "\(command) couldn’t finish the update. \(detail)"
            }
        }
    }
}
