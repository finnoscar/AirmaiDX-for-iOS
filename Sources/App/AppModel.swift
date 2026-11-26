import Foundation
import SwiftUI
import AirmaiDXRuntimeCore

@MainActor
final class AppModel: ObservableObject {
    @Published var configuration: AirmaiConfiguration
    @Published private(set) var importedHDD: ImportedHDD?
    @Published private(set) var libraryEntries: [HDDLibraryEntry] = []
    @Published private(set) var hasManagedHDD = false
    @Published private(set) var removingEntryID: String?
    @Published var importing = false
    @Published private(set) var managingMusic = false
    @Published var importProgress: HDDImportProgress?
    @Published var alertMessage: String?
    @Published private(set) var debuggerJITStatus = DebuggerJITStatus.current()
    @Published var rawConfigurations: [String: String] = [
        "mai2.ini": "",
        "segatools.ini": "",
        "AquaMai.toml": "",
        "config_common.json": "",
        "config_server.json": "",
        "config_client.json": ""
    ]
    @Published var savedConfigurationNames: Set<String> = []

    let supportedConfigurationNames = [
        "mai2.ini", "segatools.ini", "AquaMai.toml",
        "config_common.json", "config_server.json", "config_client.json"
    ]

    private let settingsKey = "AirmaiDXRuntime.Configuration.v3"
    private let legacySettingsKey = "AirmaiDXRuntime.Configuration.v2"
    private let defaults: UserDefaults
    private let hddKey = "AirmaiDXRuntime.ImportedHDD.v1"
    private static var library: HDDLibrary {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return HDDLibrary(root: support.appendingPathComponent("AirmaiDX/Library", isDirectory: true))
    }

    var managingHDD: Bool { importing || removingEntryID != nil || managingMusic }

    func manageMusic<T: Sendable>(_ operation: @escaping @Sendable () throws -> T) async throws -> T {
        guard !managingHDD, hasManagedHDD else { throw MusicLibraryError.message("请先停止游戏，再修改谱面。") }
        managingMusic = true
        defer { managingMusic = false }
        return try await Task.detached(priority: .userInitiated, operation: operation).value
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let decoder = JSONDecoder()
        if let data = defaults.data(forKey: settingsKey), let value = try? decoder.decode(AirmaiConfiguration.self, from: data) {
            configuration = value
        } else if let data = defaults.data(forKey: legacySettingsKey),
                  var value = try? decoder.decode(AirmaiConfiguration.self, from: data) {
            // The previous toggle only validated fields that the current HDD could overwrite.
            // Keep those values for editing, but require an explicit choice to make them manual.
            value.network.enabled = false
            configuration = value
        } else {
            configuration = AirmaiConfiguration()
        }
        // JIT is process state, not a preference that survives an app restart.
        configuration.jit.readiness = .notPrepared
        refreshLibrary()
        if let data = defaults.data(forKey: hddKey), let saved = try? decoder.decode(ImportedHDD.self, from: data) {
            if let game = try? Self.library.resolve(saved.id) {
                activate(game)
            } else if !libraryEntries.contains(where: { $0.gameID == saved.id }) {
                // Keep the legacy record visible without treating it as a runnable copy.
                importedHDD = saved
            }
        }
        if importedHDD == nil { selectNewestAvailable() }
    }

    private func refreshLibrary() {
        do { libraryEntries = try Self.library.entries() }
        catch { alertMessage = error.localizedDescription }
    }

    func selectHDD(_ id: UUID) {
        guard !managingHDD else { return }
        do { activate(try Self.library.resolve(id)) }
        catch { alertMessage = error.localizedDescription }
    }

    private func selectNewestAvailable() {
        for entry in libraryEntries where entry.canSelect {
            if let id = entry.gameID, let game = try? Self.library.resolve(id) {
                activate(game)
                return
            }
        }
    }

    private func activate(_ game: ImportedHDD) {
        if importedHDD?.id != game.id { loadManualNetwork(for: game.id) }
        importedHDD = game
        hasManagedHDD = true
        if let data = try? JSONEncoder().encode(game) { defaults.set(data, forKey: hddKey) }
        loadRawConfigurations(from: URL(fileURLWithPath: game.packagePath))
    }

    func removeHDD(_ entry: HDDLibraryEntry) {
        guard !managingHDD else { return }
        removingEntryID = entry.id
        alertMessage = nil
        Task {
            defer { removingEntryID = nil }
            let library = Self.library
            do {
                try await Task.detached(priority: .userInitiated) { try library.removeCopy(entry.id) }.value
                if let id = entry.gameID { defaults.removeObject(forKey: manualNetworkKey(id)) }
                let removedSelectedGame = importedHDD?.id != nil && importedHDD?.id == entry.gameID
                if removedSelectedGame { clearImportedHDD() }
                refreshLibrary()
                if removedSelectedGame { selectNewestAvailable() }
            } catch {
                refreshLibrary()
                if let id = entry.gameID, importedHDD?.id == id,
                   (try? library.resolve(id)) == nil {
                    clearImportedHDD()
                    selectNewestAvailable()
                }
                alertMessage = error.localizedDescription
            }
        }
    }

    func refreshJITStatus() {
        debuggerJITStatus = .current()
    }

    private func manualNetworkKey(_ id: UUID) -> String { "AirmaiDXRuntime.ManualNetwork.\(id.uuidString)" }

    private func loadManualNetwork(for id: UUID?) {
        let saved = id.flatMap { defaults.data(forKey: manualNetworkKey($0)) }
            .flatMap { try? JSONDecoder().decode(NetworkSettings.self, from: $0) }
        configuration.network.enabled = saved?.enabled ?? false
        configuration.network.defaultHost = saved?.defaultHost ?? ""
        configuration.network.aimeDBHost = saved?.aimeDBHost ?? ""
        configuration.network.keychipID = saved?.keychipID ?? ""
        configuration.network.useHDDServerAddresses = saved?.useHDDServerAddresses
    }

    func saveRuntimePreferences() {
        if let id = importedHDD?.id, let data = try? JSONEncoder().encode(configuration.network) {
            defaults.set(data, forKey: manualNetworkKey(id))
        }
        // Only interface and transport preferences are shared between HDDs.
        var global = configuration
        global.network.enabled = false
        global.network.defaultHost = ""
        global.network.aimeDBHost = ""
        global.network.keychipID = ""
        global.network.useHDDServerAddresses = nil
        if let data = try? JSONEncoder().encode(global) { defaults.set(data, forKey: settingsKey) }
    }

    func saveConfiguration() {
        do {
            _ = try configuration.validated()
            if configuration.network.enabled, configuration.network.useHDDServerAddresses == true, !packageNetworkProfile.hasServerAddresses {
                throw ConfigurationError.invalidHost
            }
            synchronizeStructuredConfiguration()
            for name in supportedConfigurationNames where !(rawConfigurations[name] ?? "").isEmpty {
                try persistRawConfiguration(named: name)
                savedConfigurationNames.insert(name)
            }
            saveRuntimePreferences()
        } catch {
            alertMessage = error.localizedDescription
        }
    }

    func importHDD(from url: URL) {
        guard !managingHDD else { return }
        SupportLogs.shared.record(.importing, "validatingAndCopying", reset: true)
        importing = true
        importProgress = nil
        alertMessage = nil
        Task {
            let accessing = url.startAccessingSecurityScopedResource()
            let previousIdleSetting = UIApplication.shared.isIdleTimerDisabled
            UIApplication.shared.isIdleTimerDisabled = true
            defer {
                UIApplication.shared.isIdleTimerDisabled = previousIdleSetting
                if accessing { url.stopAccessingSecurityScopedResource() }
                importing = false
            }
            do {
                let library = Self.library
                let result = try await Task.detached(priority: .userInitiated) {
                    try library.importCopy(from: url) { [weak self] update in
                        Task { @MainActor in self?.importProgress = update }
                    }
                }.value
                SupportLogs.shared.record(.importing, "finished")
                activate(result)
                refreshLibrary()
            } catch {
                SupportLogs.shared.record(.importing, "failed", details: HDDUserDiagnostics.failure(error))
                alertMessage = error.localizedDescription
            }
        }
    }

    func clearImportedHDD() {
        importedHDD = nil
        loadManualNetwork(for: nil)
        hasManagedHDD = false
        rawConfigurations = Dictionary(uniqueKeysWithValues: supportedConfigurationNames.map { ($0, "") })
        savedConfigurationNames = []
        defaults.removeObject(forKey: hddKey)
    }

    @discardableResult
    func saveRawConfiguration(named name: String, text: String? = nil) -> Bool {
        let previous = rawConfigurations[name]
        if let text { rawConfigurations[name] = text }
        do {
            try persistRawConfiguration(named: name)
            savedConfigurationNames.insert(name)
            hydrateStructuredConfiguration()
            return true
        } catch {
            rawConfigurations[name] = previous
            alertMessage = error.localizedDescription
            return false
        }
    }

    func hasConfiguration(_ name: String) -> Bool {
        !(rawConfigurations[name] ?? "").isEmpty
    }

    var packageNetworkProfile: HDDNetworkProfile {
        HDDNetworkProfile(SettingsDocument(text: rawConfigurations["segatools.ini", default: ""]))
    }

    var automaticKeyChip: String? { packageNetworkProfile.maskedMachineID }

    private func loadRawConfigurations(from package: URL) {
        let library = Self.library
        let runtime = library.root.deletingLastPathComponent().appendingPathComponent("Runtime")
        let importedSegatools = importedHDD.flatMap { HDDLaunchPreparation(library: library, runtimeRoot: runtime).importedSegatools(for: $0.id) }
        let packageFiles = (try? FileManager.default.contentsOfDirectory(at: package, includingPropertiesForKeys: nil)) ?? []
        savedConfigurationNames = []
        rawConfigurations = Dictionary(uniqueKeysWithValues: supportedConfigurationNames.map { ($0, "") })
        for name in supportedConfigurationNames {
            let override = overrideURL(for: name)
            let legacy = name == "segatools.ini" ? overrideURL(for: "segatools.ini", legacy: true) : override
            let source = packageFiles.first { $0.lastPathComponent.caseInsensitiveCompare(name) == .orderedSame } ?? package.appendingPathComponent(name)
            let currentEdit = FileManager.default.fileExists(atPath: override.path)
            let legacyEdit = FileManager.default.fileExists(atPath: legacy.path)
            let file = currentEdit ? override : legacyEdit ? legacy : source
            guard let data = try? Data(contentsOf: file) else { continue }
            let text = String(data: data, encoding: .utf8)
                ?? String(data: data, encoding: .utf16)
                ?? String(decoding: data, as: UTF8.self)
            if name == "segatools.ini", !currentEdit, let importedSegatools {
                // Legacy saved INIs could be snapshots of a runtime override,
                // rather than an intentional setting. Keep their other fields.
                rawConfigurations[name] = HDDNetworkProfile.restoringImportedSettings(in: text, from: importedSegatools)
            } else {
                rawConfigurations[name] = text
            }
            if currentEdit || legacyEdit { savedConfigurationNames.insert(name) }
        }
        hydrateStructuredConfiguration()
    }

    private func synchronizeStructuredConfiguration() {
        if let text = rawConfigurations["mai2.ini"], !text.isEmpty {
            var document = SettingsDocument(text: text)
            document.set(section: "AM", key: "DummyTouchPanel", value: configuration.cabinet.dummyTouchPanel ? "1" : "0")
            rawConfigurations["mai2.ini"] = document.text
        }
    }

    private func hydrateStructuredConfiguration() {
        if let text = rawConfigurations["mai2.ini"], !text.isEmpty {
            let value = SettingsDocument(text: text).value(section: "AM", key: "DummyTouchPanel")
            if !value.isEmpty { configuration.cabinet.dummyTouchPanel = ["1", "true"].contains(value.lowercased()) }
        }
    }

    private func persistRawConfiguration(named name: String) throws {
        guard importedHDD != nil, supportedConfigurationNames.contains(name), let text = rawConfigurations[name], !text.isEmpty else {
            throw ConfigurationStorageError.missingConfiguration
        }
        guard !text.contains("\0") else { throw ConfigurationStorageError.invalidCharacters }
        if name.hasSuffix(".json") {
            guard let data = text.data(using: .utf8) else { throw ConfigurationStorageError.invalidEncoding }
            _ = try JSONSerialization.jsonObject(with: data)
        }
        let destination = overrideURL(for: name)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = text.data(using: .utf8) else { throw ConfigurationStorageError.invalidEncoding }
        try data.write(to: destination, options: .atomic)
    }

    private func overrideURL(for name: String, legacy: Bool = false) -> URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let identity = importedHDD?.id.uuidString ?? "unassigned"
        return root.appendingPathComponent("AirmaiDX/Configuration", isDirectory: true)
            .appendingPathComponent(identity, isDirectory: true)
            .appendingPathComponent(name == "segatools.ini" && !legacy ? "segatools.user.ini" : name)
    }
}

private enum ConfigurationStorageError: LocalizedError {
    case missingConfiguration
    case invalidCharacters
    case invalidEncoding

    var errorDescription: String? {
        switch self {
        case .missingConfiguration: return String(localized: "这个配置文件尚未从 HDD 读取。")
        case .invalidCharacters: return String(localized: "配置内容包含无效字符。")
        case .invalidEncoding: return String(localized: "配置内容无法保存为 UTF-8。")
        }
    }
}

