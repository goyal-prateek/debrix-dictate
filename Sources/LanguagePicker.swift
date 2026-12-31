import SwiftUI

@MainActor
@Observable
final class LanguageSettings {
    private static let preferenceKey = "DictationLanguage"
    let catalog: LanguageCatalog
    let files: LanguagePackFiles

    private let installer: LanguagePackInstaller
    private let defaults: UserDefaults
    @ObservationIgnored private var downloadTask: Task<Void, Never>?

    private(set) var selectedCode = "en"
    private(set) var installed: Set<String> = []
    private(set) var downloading: LanguageCatalog.Pack?
    private(set) var errorMessage: String?

    init(
        resources: URL,
        storage: URL = URL.applicationSupportDirectory.appending(path: "Local Dictation/Language Packs"),
        defaults: UserDefaults = .standard
    ) {
        self.defaults = defaults
        let catalog = (try? LanguageCatalog.load(from: resources.appending(path: "TinyASRLanguages.json")))
            ?? .bundledOnly
        self.catalog = catalog
        let files = LanguagePackFiles(resources: resources, downloads: storage.appending(path: catalog.revision))
        self.files = files
        installer = LanguagePackInstaller(revision: catalog.revision, directory: files.downloads, vadURL: files.vadURL)
        refresh()
        if let saved = defaults.string(forKey: Self.preferenceKey), canSelect(saved) { selectedCode = saved }
    }

    var cleanupAvailable: Bool { selectedCode == "en" || selectedCode == LanguageCatalog.automatic }

    var codes: [String] { Array(Set(catalog.packs.flatMap(\.codes))) }

    func pack(for code: String) -> LanguageCatalog.Pack? {
        let matches = catalog.packs(for: code)
        return matches.first { installed.contains($0.id) } ?? matches.first
    }

    func refresh() {
        installed = Set(catalog.packs.filter(files.isInstalled).map(\.id))
    }

    func select(_ code: String) -> Bool {
        refresh()
        guard canSelect(code) else {
            errorMessage = "Download this language before using it."
            return false
        }
        selectedCode = code
        defaults.set(code, forKey: Self.preferenceKey)
        errorMessage = nil
        return true
    }

    func download(_ pack: LanguageCatalog.Pack) {
        guard downloadTask == nil, !pack.bundled, !installed.contains(pack.id) else { return }
        downloading = pack
        errorMessage = nil
        downloadTask = Task { [weak self, installer] in
            defer {
                self?.downloadTask = nil
                self?.downloading = nil
            }
            do {
                _ = try await installer.download(pack)
                self?.refresh()
            } catch {
                if !Task.isCancelled { self?.errorMessage = error.localizedDescription }
            }
        }
    }

    func cancelDownload() {
        downloadTask?.cancel()
    }

    private func canSelect(_ code: String) -> Bool {
        if code == LanguageCatalog.automatic { return true }
        return pack(for: code).map { installed.contains($0.id) } ?? false
    }
}

struct LanguagePicker: View {
    let settings: LanguageSettings
    let canSelect: () -> Bool
    let select: (String) -> Void

    @State private var query = ""
    @State private var indianLanguagesOnly = false

    private var visibleCodes: [String] {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let available = Set(settings.catalog.packs.filter { settings.installed.contains($0.id) }.flatMap(\.codes))
        return settings.codes.filter { code in
            (!indianLanguagesOnly || settings.catalog.isIndianLanguage(code)) &&
                (search.isEmpty || settings.catalog.name(for: code).localizedCaseInsensitiveContains(search)
                    || code.localizedCaseInsensitiveContains(search))
        }.sorted { lhs, rhs in
            let leftInstalled = available.contains(lhs)
            let rightInstalled = available.contains(rhs)
            if leftInstalled != rightInstalled { return leftInstalled }
            return settings.catalog.name(for: lhs).localizedStandardCompare(settings.catalog.name(for: rhs))
                == .orderedAscending
        }
    }

    var body: some View {
        let codes = visibleCodes
        VStack(spacing: 0) {
            VStack(spacing: 10) {
                TextField("Search languages", text: $query)
                    .textFieldStyle(.roundedBorder)
                Picker("Language group", selection: $indianLanguagesOnly) {
                    Text("All Languages").tag(false)
                    Text("Indian Languages").tag(true)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }
            .padding(14)
            Divider()
            automaticRow
            Divider()
            if codes.isEmpty {
                Text("No matching languages")
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity)
            } else {
                List(codes, id: \.self) { code in
                    if let pack = settings.pack(for: code) {
                        languageRow(code, pack: pack)
                    }
                }
            }

            if let error = settings.errorMessage {
                Divider()
                Text(error)
                    .foregroundStyle(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            if settings.downloading != nil {
                Divider()
                HStack {
                    ProgressView()
                        .controlSize(.small)
                    Text("Downloading language pack…")
                        .lineLimit(1)
                    Spacer()
                    Button("Cancel") { settings.cancelDownload() }
                }
                .padding(12)
            }
        }
        .frame(minWidth: 425, minHeight: 400)
    }

    private var automaticRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text("Auto Detect").font(.headline)
                Text("One language per take. Requires its pack.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if settings.selectedCode == LanguageCatalog.automatic {
                Image(systemName: "checkmark")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Selected")
            } else {
                Button("Use") { select(LanguageCatalog.automatic) }
                    .accessibilityLabel("Use Auto Detect")
                    .disabled(!canSelect())
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func languageRow(_ code: String, pack: LanguageCatalog.Pack) -> some View {
        let title = settings.catalog.name(for: code)
        return HStack {
            Text(title)
            Spacer()
            if code == settings.selectedCode, settings.installed.contains(pack.id) {
                Image(systemName: "checkmark")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityLabel("Selected")
            } else if settings.installed.contains(pack.id) {
                Button("Use") { select(code) }
                    .accessibilityLabel("Use \(title)")
                    .disabled(!canSelect())
            } else if settings.downloading?.id == pack.id {
                Text("Downloading…").foregroundStyle(.secondary)
            } else {
                Text(ByteCountFormatter.string(fromByteCount: pack.bytes, countStyle: .file))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Button("Download") { settings.download(pack) }
                    .accessibilityLabel("Download \(title)")
                    .disabled(settings.downloading != nil)
            }
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .padding(.vertical, 3)
    }
}
