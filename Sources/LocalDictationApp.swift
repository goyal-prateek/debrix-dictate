import AppKit
import ApplicationServices
import AVFoundation
import Observation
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
                .accessibilityLabel("Local Dictation")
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
    var needsPermission = false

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

@MainActor
private final class DictationAppDelegate: NSObject, NSApplicationDelegate {
    let feedback = MenuFeedback()
    let cleanup = CleanupSettings()
    let hold = HoldSettings()
    let languages: LanguageSettings
    private let trigger: any Trigger = MacHotKey()
    private let holdTrigger = MacHoldShortcut()
    private let transcriber: LanguageTranscriber
    private var transcriberWarmup: Task<Void, Never>?
    private var cleanupWarmup: Task<Void, Never>?
    private var languageWindow: NSWindowController?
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
        applyHoldSettings()
        do {
            try trigger.install { [weak self] in self?.controller.toggle() }
        } catch {
            feedback.show(DictationStatus(message: error.localizedDescription))
        }
        warmTranscriber()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        if hold.enabled, hold.needsPermission { applyHoldSettings() }
    }

    func setHoldEnabled(_ enabled: Bool) {
        hold.setEnabled(enabled)
        applyHoldSettings()
    }

    func chooseHoldShortcut() {
        holdTrigger.uninstall()
        if let shortcut = HoldShortcutRecorder.choose() {
            hold.setShortcut(shortcut)
            hold.setEnabled(true)
        }
        applyHoldSettings()
    }

    func enableHoldAccess() {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        if !CGPreflightListenEventAccess() { _ = CGRequestListenEventAccess() }
        applyHoldSettings()
    }

    private func applyHoldSettings() {
        guard hold.enabled else {
            holdTrigger.uninstall()
            hold.needsPermission = false
            return
        }
        hold.needsPermission = !holdTrigger.install(hold.shortcut) { [weak self] event in
            switch event {
            case .pressed: self?.controller.beginHold()
            case .released: self?.controller.endHold()
            case .cancelled: self?.controller.endHold(cancelled: true)
            }
        }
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
        Text(status.message)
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
        Button("Dictation Language · \(delegate.languages.catalog.name(for: delegate.languages.selectedCode))…") {
            delegate.chooseLanguage()
        }
        .disabled(status.phase != .idle)

        Picker("Qwen Mode", selection: Binding(
            get: { delegate.cleanup.mode },
            set: { delegate.setCleanupMode($0) }
        )) {
            Text("Off").tag(nil as QwenRewriter.Mode?)
            Text("Cleanup").tag(Optional(QwenRewriter.Mode.cleanup))
            Text("Smart Dictation").tag(Optional(QwenRewriter.Mode.smart))
        }
        .disabled(!delegate.languages.cleanupAvailable || delegate.cleanup.modelURL == nil || status.phase != .idle)
        Button("Choose Qwen Model…") { delegate.chooseCleanupModel() }
            .disabled(status.phase != .idle)
        if let modelURL = delegate.cleanup.modelURL {
            Text(modelURL.lastPathComponent)
        }
        if let cleanupStatus = delegate.cleanup.status {
            Text(cleanupStatus)
        }
        if !delegate.languages.cleanupAvailable {
            Text("Qwen modes are available for English.")
        }

        Divider()
        Toggle("Hold to Dictate", isOn: Binding(
            get: { delegate.hold.enabled },
            set: { delegate.setHoldEnabled($0) }
        ))
        .disabled(status.phase != .idle)
        Button("Hold Shortcut · \(delegate.hold.shortcut.label)…") { delegate.chooseHoldShortcut() }
            .disabled(status.phase != .idle)
        if delegate.hold.needsPermission {
            Button("Enable Hold Shortcut Access…") { delegate.enableHoldAccess() }
                .disabled(status.phase != .idle)
        }

        if !AXIsProcessTrusted() || !CGPreflightPostEventAccess() {
            Button("Enable Pasting…") {
                let options = ["AXTrustedCheckOptionPrompt": true]
                if AXIsProcessTrustedWithOptions(options as CFDictionary) {
                    _ = CGRequestPostEventAccess()
                }
            }
        }
        let microphone = AVCaptureDevice.authorizationStatus(for: .audio)
        if microphone == .denied || microphone == .restricted {
            Button("Open Microphone Settings…") {
                if let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
                    NSWorkspace.shared.open(settings)
                }
            }
        }
        Text("Shortcut  ⌃⇧Space")
        Button("Quit Local Dictation") { NSApplication.shared.terminate(nil) }
    }
}
