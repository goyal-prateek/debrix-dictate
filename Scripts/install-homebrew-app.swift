import AppKit
import Darwin
import Foundation
import Security

@main
struct HomebrewAppInstaller {
    static let identifier = "local.dictation.macos"
    static let appName = "Debrix Dictate.app"

    struct Options {
        var source: URL
        var destination: URL
        var installOnly = false
        var minimumVersion: String?
        var priorProcess: pid_t?
        var printVersion = false

        init(_ arguments: [String]) throws {
            var arguments = arguments.makeIterator()
            guard let sourcePath = arguments.next() else { throw InstallError.invalidArguments }
            source = URL(fileURLWithPath: sourcePath).resolvingSymlinksInPath()
            let system = URL(fileURLWithPath: "/Applications").appending(path: appName)
            destination = Bundle(url: system)?.bundleIdentifier == identifier
                ? system
                : FileManager.default.homeDirectoryForCurrentUser.appending(path: "Applications").appending(path: appName)
            while let option = arguments.next() {
                switch option {
                case "--install-only": installOnly = true
                case "--version": printVersion = true
                case "--app-dir":
                    guard let path = arguments.next(), !path.isEmpty else { throw InstallError.invalidArguments }
                    destination = URL(fileURLWithPath: path, isDirectory: true).appending(path: appName)
                case "--minimum-version":
                    guard let version = arguments.next() else { throw InstallError.invalidArguments }
                    minimumVersion = version
                case "--wait-for":
                    guard let value = arguments.next(), let pid = pid_t(value), pid > 1 else {
                        throw InstallError.invalidArguments
                    }
                    priorProcess = pid
                default: throw InstallError.invalidArguments
                }
            }
        }
    }

    struct Build {
        let version: String
        let number: Int

        init(_ app: URL) throws {
            guard let bundle = Bundle(url: app), bundle.bundleIdentifier == identifier,
                  let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
                  let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String,
                  let number = Int(build) else { throw InstallError.invalidBundle(app.path) }
            self.version = version
            self.number = number
        }
    }

    static func main() {
        do {
            let options = try Options(Array(CommandLine.arguments.dropFirst()))
            let build = try Build(options.source)
            if options.printVersion {
                print(build.version)
                return
            }
            if let minimum = options.minimumVersion, build.version.compare(minimum, options: .numeric) == .orderedAscending {
                throw InstallError.updateNotAvailable(build.version)
            }
            if let pid = options.priorProcess { try waitForExit(pid) }
            try install(options, build: build)
            if !options.installOnly { try launch(options.destination) }
        } catch {
            FileHandle.standardError.write(Data("Debrix Dictate: \(error.localizedDescription)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    static func waitForExit(_ pid: pid_t) throws {
        let deadline = Date().addingTimeInterval(15)
        while kill(pid, 0) == 0 || errno == EPERM {
            guard Date() < deadline else { throw InstallError.stillRunning }
            Thread.sleep(forTimeInterval: 0.1)
        }
    }

    static func install(_ options: Options, build: Build) throws {
        let files = FileManager.default
        let destination = options.destination
        let parent = destination.deletingLastPathComponent()
        try files.createDirectory(at: parent, withIntermediateDirectories: true)
        let directory = open(parent.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(directory) }
        guard flock(directory, LOCK_EX | LOCK_NB) == 0 else { throw InstallError.installInProgress }

        let exists = files.fileExists(atPath: destination.path)
        if exists {
            let current = try Build(destination)
            if current.number >= build.number {
                try verifySignature(destination)
                return
            }
        }
        if !options.installOnly, NSRunningApplication.runningApplications(withBundleIdentifier: identifier)
            .contains(where: { $0.bundleURL?.resolvingSymlinksInPath() == destination.resolvingSymlinksInPath() }) {
            throw InstallError.stillRunning
        }

        var template = Array(parent.appending(path: ".debrix-install.XXXXXX").path.utf8CString)
        let temporary = try template.withUnsafeMutableBufferPointer { buffer -> URL in
            guard let base = buffer.baseAddress, mkdtemp(base) != nil else { throw POSIXError(.EIO) }
            return URL(fileURLWithPath: String(cString: base), isDirectory: true)
        }
        defer { try? files.removeItem(at: temporary) }

        let staged = temporary.appending(path: appName)
        try files.copyItem(at: options.source, to: staged)
        try verifySignature(staged)
        let mode = exists ? UInt32(RENAME_SWAP) : UInt32(RENAME_EXCL)
        guard renamex_np(staged.path, destination.path, mode) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func verifySignature(_ app: URL) throws {
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(app as CFURL, [], &code) == errSecSuccess,
              let code,
              SecStaticCodeCheckValidity(code, SecCSFlags(rawValue: kSecCSStrictValidate), nil) == errSecSuccess
        else { throw InstallError.invalidBundle(app.path) }
    }

    static func launch(_ app: URL) throws {
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = [app.path]
        try open.run()
        open.waitUntilExit()
        guard open.terminationStatus == 0 else { throw InstallError.launchFailed }
    }

    private enum InstallError: LocalizedError {
        case invalidArguments
        case invalidBundle(String)
        case updateNotAvailable(String)
        case installInProgress
        case stillRunning
        case launchFailed

        var errorDescription: String? {
            switch self {
            case .invalidArguments: "Expected --version, --install-only, or --app-dir <directory>."
            case .invalidBundle(let path): "Couldn’t verify Debrix Dictate at \(path)."
            case .updateNotAvailable(let version): "Homebrew still has version \(version). Try again after the tap updates."
            case .installInProgress: "Another installation is in progress. Try again in a moment."
            case .stillRunning: "Quit Debrix Dictate, then run debrix-dictate again."
            case .launchFailed: "The app was installed but couldn’t reopen."
            }
        }
    }
}
