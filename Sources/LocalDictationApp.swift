import AppKit
import ApplicationServices
import AVFoundation
import Observation
import OSLog
import SwiftUI
import UniformTypeIdentifiers

@main
struct LocalDictationApp: App {
    @NSApplicationDelegateAdaptor private var delegate: DictationAppDelegate

    var body: some Scene {
        MenuBarExtra {
            DictationMenu(delegate: delegate)
        } label: {
            Image(systemName: delegate.feedback.symbol)
                .accessibilityLabel("Debrix Dictate")
                .accessibilityValue(delegate.feedback.status.message)
        }
    }
}

@MainActor
@Observable
private final class MenuFeedback: SessionFeedback {
    private(set) var status = DictationStatus()
    @ObservationIgnored private let hud = DictationHUD()

    var symbol: String {
        switch status.phase {
        case .idle: "mic"
        case .preparing: "ellipsis.circle"
        case .recording: "mic.fill"
        case .processing: "waveform"
        }
    }

    func show(_ status: DictationStatus) {
        self.status = status
        hud.show(status)
    }
}

@MainActor
@Observable
private final class CleanupSettings {
    private static let modeKey = "QwenMode"
    private static let modelKey = "QwenModelPath"
    private(set) var mode: QwenRewriter.Mode?
    private(set) var modelURL = UserDefaults.standard.string(forKey: modelKey).map { URL(fileURLWithPath: $0) }
    var status: String?

    init() {
        let defaults = UserDefaults.standard
        if let setting = defaults.string(forKey: Self.modeKey) {
            mode = QwenRewriter.Mode(rawValue: setting)
        } else if defaults.bool(forKey: "QwenCleanupEnabled") {
            mode = .cleanup
        }
    }

    func setMode(_ mode: QwenRewriter.Mode?) {
        self.mode = mode
        UserDefaults.standard.set(mode?.rawValue ?? "off", forKey: Self.modeKey)
    }

    func selectModel(_ url: URL) {
        modelURL = url
        UserDefaults.standard.set(url.path, forKey: Self.modelKey)
    }
}

@MainActor
@Observable
private final class HoldSettings {
    private static let enabledKey = "HoldToDictateEnabled"
    private static let shortcutKey = "HoldToDictateShortcut"

    private(set) var enabled = UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    private(set) var shortcut: HoldShortcut = {
        guard let data = UserDefaults.standard.data(forKey: shortcutKey),
              let saved = try? JSONDecoder().decode(HoldShortcut.self, from: data),
              let shortcut = HoldShortcut(keys: saved.keys)
        else { return .globe }
        return shortcut
    }()
    var isListening = false

    func setEnabled(_ enabled: Bool) {
        self.enabled = enabled
        UserDefaults.standard.set(enabled, forKey: Self.enabledKey)
    }

    func setShortcut(_ shortcut: HoldShortcut) {
        self.shortcut = shortcut
        if let data = try? JSONEncoder().encode(shortcut) {
            UserDefaults.standard.set(data, forKey: Self.shortcutKey)
        }
    }
}

private enum DictationPermission: String, Identifiable {
    case inputMonitoring = "Input Monitoring"
    case accessibility = "Accessibility"
    case microphone = "Microphone"

    var id: Self { self }

    var name: String {
        guard self == .accessibility else { return rawValue }
        if #available(macOS 27.3, *) { return "System & App Protection Override" }
        if #available(macOS 27.0, *) { return "Device Control and Data Access" }
        return rawValue
    }

    var explanation: String {
        switch self {
        case .inputMonitoring: "Use your hold shortcut in other apps."
        case .accessibility: "Use hold shortcuts and paste into other apps."
        case .microphone: "Record your voice when you dictate."
        }
    }

    var settingsPane: String {
        switch self {
        case .inputMonitoring: "Privacy_ListenEvent"
        case .accessibility: "Privacy_Accessibility"
        case .microphone: "Privacy_Microphone"
        }
    }
}

@MainActor
@Observable
private final class DictationAccess {
    var missing: [DictationPermission] = []
}

@MainActor
private final class DictationAppDelegate: NSObject, NSApplicationDelegate {
    private static let logger = Logger(subsystem: "local.dictation.macos", category: "Permissions")
    let feedback = MenuFeedback()
    let cleanup = CleanupSettings()
    let hold = HoldSettings()
    let access = DictationAccess()
    let languages: LanguageSettings
    private let trigger: any Trigger = MacHotKey()
    private let holdTrigger = MacHoldShortcut()
    private let transcriber: LanguageTranscriber
    private var transcriberWarmup: Task<Void, Never>?
    private var cleanupWarmup: Task<Void, Never>?
    private var languageWindow: NSWindowController?
    private var settingsWindow: NSWindowController?
    private var recordingShortcut = false
    let controller: SessionController

    override init() {
        let resources = Bundle.main.resourceURL ?? Bundle.main.bundleURL.appendingPathComponent("Contents/Resources")
        let languages = LanguageSettings(resources: resources)
        let transcriber = LanguageTranscriber(catalog: languages.catalog, files: languages.files)
        self.languages = languages
        self.transcriber = transcriber
        controller = SessionController(
            audio: MacAudioCapture(),
            transcriber: transcriber,
            language: languages.selectedCode,
            output: MacTextOutput(),
            feedback: feedback
        )
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        applyCleanupSettings()
        refreshAccess()
        Self.logger.notice("Hold listener installed: \(self.hold.isListening, privacy: .public), missing access: \(self.access.missing.map(\.rawValue).joined(separator: ", "), privacy: .public)")
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(activeAppChanged), name: NSWorkspace.didActivateApplicationNotification, object: nil
        )
        do {
            try trigger.install { [weak self] in self?.controller.toggle() }
        } catch {
            feedback.show(DictationStatus(message: error.localizedDescription))
        }
        warmTranscriber()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        refreshAccess()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showSettings() }
        return true
    }

    @objc private func activeAppChanged() {
        refreshAccess()
    }

    func setHoldEnabled(_ enabled: Bool) {
        hold.setEnabled(enabled)
        resetHoldShortcut()
        refreshAccess()
    }

    func chooseHoldShortcut() {
        recordingShortcut = true
        resetHoldShortcut()
        if let shortcut = HoldShortcutRecorder.choose() {
            hold.setShortcut(shortcut)
            hold.setEnabled(true)
        }
        recordingShortcut = false
        refreshAccess()
    }

    func openAccessSettings(_ permission: DictationPermission) {
        switch permission {
        case .inputMonitoring:
            if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        case .accessibility:
            if !AXIsProcessTrusted() {
                _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
            } else if !CGPreflightPostEventAccess() {
                _ = CGRequestPostEventAccess()
            }
        case .microphone:
            break
        }
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(permission.settingsPane)") {
            NSWorkspace.shared.open(url)
        }
    }

    private func resetHoldShortcut() {
        holdTrigger.uninstall()
        hold.isListening = false
    }

    func refreshAccess() {
        let canListen = CGPreflightListenEventAccess()
        let canPaste = AXIsProcessTrusted() && CGPreflightPostEventAccess()
        if hold.enabled, !hold.isListening, !recordingShortcut {
            hold.isListening = holdTrigger.install(hold.shortcut) { [weak self] event in
                switch event {
                case .pressed: self?.controller.beginHold()
                case .released: self?.controller.endHold()
                case .cancelled: self?.controller.endHold(cancelled: true)
                }
            }
        }

        var missing: [DictationPermission] = []
        if hold.enabled, !hold.isListening, !canListen { missing.append(.inputMonitoring) }
        if !canPaste { missing.append(.accessibility) }
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        if microphone == .denied || microphone == .restricted { missing.append(.microphone) }
        if access.missing != missing { access.missing = missing }
    }

    func showSettings() {
        refreshAccess()
        if settingsWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 490, height: 395),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Debrix Dictate Settings"
            window.minSize = NSSize(width: 450, height: 330)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: DictationSettingsView(delegate: self))
            window.center()
            settingsWindow = NSWindowController(window: window)
        }
        NSApplication.shared.activate()
        settingsWindow?.showWindow(nil)
        settingsWindow?.window?.makeKeyAndOrderFront(nil)
    }

    func setCleanupMode(_ mode: QwenRewriter.Mode?) {
        cleanup.setMode(mode)
        applyCleanupSettings()
    }

    func chooseLanguage() {
        languages.refresh()
        if languageWindow == nil {
            let picker = LanguagePicker(
                settings: languages,
                canSelect: { [weak self] in self?.feedback.status.phase == .idle },
                select: { [weak self] code in self?.selectLanguage(code) }
            )
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 500),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Dictation Languages"
            window.minSize = NSSize(width: 425, height: 400)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: picker)
            window.center()
            languageWindow = NSWindowController(window: window)
        }
        NSApplication.shared.activate()
        languageWindow?.showWindow(nil)
        languageWindow?.window?.makeKeyAndOrderFront(nil)
    }

    private func selectLanguage(_ code: String) {
        let cleanupWasAvailable = languages.cleanupAvailable
        guard feedback.status.phase == .idle, languages.select(code) else { return }
        controller.setTranscriber(transcriber, language: code)
        warmTranscriber()
        if cleanupWasAvailable != languages.cleanupAvailable { applyCleanupSettings() }
    }

    private func warmTranscriber() {
        transcriberWarmup?.cancel()
        let language = languages.selectedCode
        transcriberWarmup = Task(priority: .utility) { [transcriber] in
            try? await transcriber.preload(language: language)
        }
    }

    func chooseCleanupModel() {
        let panel = NSOpenPanel()
        panel.title = "Choose a local Qwen model"
        panel.allowedContentTypes = [UTType(filenameExtension: "gguf") ?? .data]
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        NSApplication.shared.activate()
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url, let self else { return }
            cleanup.selectModel(url)
            applyCleanupSettings()
        }
    }

    private func applyCleanupSettings() {
        cleanupWarmup?.cancel()
        guard languages.cleanupAvailable, let mode = cleanup.mode, let modelURL = cleanup.modelURL else {
            controller.setRewriter(nil)
            cleanupWarmup = nil
            cleanup.status = nil
            return
        }
        let rewriter = QwenRewriter(modelURL: modelURL, mode: mode)
        controller.setRewriter(rewriter)
        cleanup.status = "Loading Qwen…"
        cleanupWarmup = Task(priority: .utility) { [weak self] in
            do {
                try await rewriter.preload()
                guard !Task.isCancelled else { return }
                self?.cleanup.status = nil
            } catch {
                guard !Task.isCancelled else { return }
                self?.cleanup.status = "Qwen unavailable. Using raw transcripts."
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        languages.cancelDownload()
        transcriberWarmup?.cancel()
        cleanupWarmup?.cancel()
        trigger.uninstall()
        holdTrigger.uninstall()
        controller.cancel()
    }
}

private struct DictationMenu: View {
    let delegate: DictationAppDelegate

    var body: some View {
        let status = delegate.feedback.status
        if status.message != "Ready" {
            Text(status.message)
        }
        switch status.phase {
        case .idle:
            Button("Start Dictation") { delegate.controller.start() }
        case .preparing, .processing:
            Button("Cancel Dictation") { delegate.controller.cancel() }
        case .recording:
            Button("Stop Dictation") { delegate.controller.stop() }
            Button("Cancel Dictation") { delegate.controller.cancel() }
        }

        if status.canCopy {
            Button("Copy Result") { delegate.controller.copyResult() }
        }

        Divider()
        Button("Language · \(delegate.languages.catalog.name(for: delegate.languages.selectedCode))…") {
            delegate.chooseLanguage()
        }
        .disabled(status.phase != .idle)
        let setupNeeded = !delegate.access.missing.isEmpty || (delegate.hold.enabled && !delegate.hold.isListening)
        Button(setupNeeded ? "Finish Setup…" : "Settings…") { delegate.showSettings() }
            .keyboardShortcut(",", modifiers: .command)

        Divider()
        Button("Quit Debrix Dictate") { NSApplication.shared.terminate(nil) }
    }
}

private struct DictationSettingsView: View {
    let delegate: DictationAppDelegate

    var body: some View {
        let idle = delegate.feedback.status.phase == .idle
        Form {
            if !delegate.access.missing.isEmpty {
                Section("Permissions") {
                    ForEach(delegate.access.missing) { permission in
                        LabeledContent {
                            Button("Open System Settings…") { delegate.openAccessSettings(permission) }
                                .accessibilityLabel("Open \(permission.name) Settings")
                        } label: {
                            Text(permission.name)
                            Text(permission.explanation)
                        }
                    }
                }
            }

            Section("Shortcuts") {
                Toggle("Hold to Dictate", isOn: Binding(
                    get: { delegate.hold.enabled },
                    set: { delegate.setHoldEnabled($0) }
                ))
                .disabled(!idle)
                if delegate.hold.enabled {
                    LabeledContent("Hold shortcut") {
                        Button("\(delegate.hold.shortcut.label)…") { delegate.chooseHoldShortcut() }
                            .accessibilityLabel("Change hold shortcut, currently \(delegate.hold.shortcut.label)")
                            .disabled(!idle)
                    }
                    if !delegate.hold.isListening {
                        if delegate.access.missing.contains(.inputMonitoring) || delegate.access.missing.contains(.accessibility) {
                            Text("Allow access above to use Hold to Dictate.")
                                .foregroundStyle(.secondary)
                        } else {
                            LabeledContent("Hold shortcut is unavailable") {
                                Button("Retry") { delegate.refreshAccess() }
                            }
                        }
                    }
                }
                LabeledContent("Start or stop dictation", value: "⌃⇧Space")
            }

            Section("Local Text Cleanup") {
                Picker("Mode", selection: Binding(
                    get: { delegate.cleanup.mode },
                    set: { delegate.setCleanupMode($0) }
                )) {
                    Text("Off").tag(nil as QwenRewriter.Mode?)
                    Text("Cleanup").tag(Optional(QwenRewriter.Mode.cleanup))
                    Text("Smart Dictation").tag(Optional(QwenRewriter.Mode.smart))
                }
                .disabled(!idle || !delegate.languages.cleanupAvailable || delegate.cleanup.modelURL == nil)
                LabeledContent("Qwen model") {
                    if let url = delegate.cleanup.modelURL {
                        Text(url.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.secondary)
                    }
                    Button("Choose…") { delegate.chooseCleanupModel() }
                        .accessibilityLabel("Choose Qwen model")
                        .disabled(!idle)
                }
                if let cleanupStatus = delegate.cleanup.status {
                    Text(cleanupStatus).foregroundStyle(.secondary)
                } else if !delegate.languages.cleanupAvailable {
                    Text("Text cleanup is available for English dictation.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
    }
}
