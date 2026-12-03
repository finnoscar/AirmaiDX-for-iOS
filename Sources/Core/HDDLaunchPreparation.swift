import Foundation

public struct PreparedHDDLaunch: Sendable {
    public let game: ImportedHDD
    public let prefix: URL
    public let package: URL
    public let windowsPackage: String
    public let session: URL
    public let network: HDDNetworkProfile
    public let networkSource: String
    public var gameAuthHost: String { network.gameHost }
    public var aimeDBHost: String { network.aimeHost }
}

public enum HDDLaunchError: LocalizedError {
    case missingFile(String)
    case unsafePath
    case unreadableConfiguration(String)
    case unsupportedBinary(String)
    case ambiguousFile(String)
    public var errorDescription: String? {
        switch self {
        case .missingFile(let name): return String(localized: "游戏启动所需文件或目录缺失：\(name)")
        case .unsafePath: return String(localized: "游戏路径超出应用内管理副本。")
        case .unreadableConfiguration(let name): return String(localized: "游戏配置格式无效：\(name)")
        case .unsupportedBinary(let name): return String(localized: "游戏组件不是可识别的 x86-64 Windows 程序：\(name)")
        case .ambiguousFile(let name): return String(localized: "存在两个仅大小写不同的游戏文件：\(name)")
        }
    }
}

/// Prepares only a committed import, never the folder chosen in the picker.
/// Stable Windows paths survive iOS container relocation and reinstall updates.
public struct HDDLaunchPreparation: Sendable {
    public let library: HDDLibrary
    public let runtimeRoot: URL
    public init(library: HDDLibrary, runtimeRoot: URL) {
        self.library = library
        self.runtimeRoot = runtimeRoot
    }

    /// New imports retain a baseline. Older apps wrote the effective KeyChip
    /// into the managed package; recover only from this HDD’s own first backup.
    public func importedSegatools(for id: UUID) -> String? {
        let baseline = library.root.appendingPathComponent(id.uuidString).appendingPathComponent(HDDLibrary.importedSegatoolsName)
        func readINI(_ file: URL) -> String? {
            guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
                  values.isRegularFile == true, values.isSymbolicLink != true,
                  let data = try? Data(contentsOf: file),
                  let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16),
                  !text.contains("\0") else { return nil }
            return text
        }
        if let source = readINI(baseline) { return source }
        let sessions = runtimeRoot.appendingPathComponent(id.uuidString).appendingPathComponent("Sessions")
        let keys: Set<URLResourceKey> = [.creationDateKey, .isDirectoryKey, .isSymbolicLinkKey]
        let directories = (try? FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: Array(keys))) ?? []
        return directories.compactMap { directory -> (URL, Date)? in
            guard UUID(uuidString: directory.lastPathComponent) != nil,
                  let values = try? directory.resourceValues(forKeys: keys),
                  values.isDirectory == true, values.isSymbolicLink != true, let date = values.creationDate else { return nil }
            return (directory, date)
        }.sorted { $0.1 < $1.1 }.lazy.compactMap { readINI($0.0.appendingPathComponent("segatools.ini.before")) }.first
    }

    public func prepare(id: UUID, configuration: AirmaiConfiguration,
                        overrides: [String: String] = [:]) throws -> PreparedHDDLaunch {
        _ = try configuration.validated()
        let game = try library.resolve(id)
        let fm = FileManager.default
        let hdd = library.root.appendingPathComponent(id.uuidString).appendingPathComponent("HDD")
            .resolvingSymlinksInPath().standardizedFileURL
        let expectedHDD = library.root.resolvingSymlinksInPath().standardizedFileURL
            .appendingPathComponent(id.uuidString).appendingPathComponent("HDD")
        guard hdd == expectedHDD else { throw HDDLaunchError.unsafePath }
        let package = URL(fileURLWithPath: game.packagePath).resolvingSymlinksInPath().standardizedFileURL
        guard package == hdd || package.path.hasPrefix(hdd.path + "/") else { throw HDDLaunchError.unsafePath }
        let layout = try HDDRuntimeLayout(package: package, hdd: hdd, overrides: overrides)
        let relative = String(package.path.dropFirst(hdd.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let windowsRoot = HDDRuntimeLayout.windowsHDDRoot
        let windowsPackage = windowsRoot + (relative.isEmpty ? "" : "\\" + relative.replacingOccurrences(of: "/", with: "\\"))
        let segatools = layout.configs["segatools.ini", default: ""]
        guard let sourceINI = layout.files["segatools.ini"] else { throw HDDLaunchError.missingFile("segatools.ini") }
        let savedINI = try Data(contentsOf: sourceINI)
        let imported = importedSegatools(for: id)
            ?? String(data: savedINI, encoding: .utf8) ?? String(data: savedINI, encoding: .utf16) ?? segatools
        let networkBase = (overrides["segatools.ini"] ?? "").isEmpty
            ? HDDNetworkProfile.restoringImportedSettings(in: segatools, from: imported)
            : segatools
        var seg = SettingsDocument(text: networkBase)
        for (key, directory) in layout.vfs {
            let suffix = String(directory.path.dropFirst(hdd.path.count)).replacingOccurrences(of: "/", with: "\\")
            seg.set(section: "vfs", key: key, value: windowsRoot + suffix)
        }
        if layout.vfs["option"] == nil {
            seg.set(section: "vfs", key: "option", value: "C:\\AirmaiDX\\Writable\\options")
        }
        seg.set(section: "aime", key: "enable", value: "1")
        seg.set(section: "aime", key: "scan", value: "0")
        seg.set(section: "aime", key: "felicaGen", value: "0")
        if layout.needsIO4 { seg.set(section: "io4", key: "enable", value: "1") }
        let networkSource = HDDNetworkProfile.apply(configuration.network, to: &seg)
        let network = HDDNetworkProfile(seg)
        if configuration.network.enabled, configuration.network.useHDDServerAddresses == true, !network.hasServerAddresses {
            throw ConfigurationError.invalidHost
        }
        if network.hasInvalidMachineID {
            throw ConfigurationError.invalidKeychip
        }
        var mai = SettingsDocument(text: layout.configs["mai2.ini", default: ""])
        mai.set(section: "AM", key: "DummyTouchPanel", value: "1")
        mai.set(section: "AM", key: "DummyLED", value: "1")
        var configs = layout.configs
        configs["mai2.ini"] = mai.text
        configs["segatools.ini"] = seg.text
        let instance = runtimeRoot.appendingPathComponent(id.uuidString)
        let prefix = instance.appendingPathComponent("Prefix")
        let session = instance.appendingPathComponent("Sessions").appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at: session, withIntermediateDirectories: true)
        if layout.vfs["option"] == nil {
            try fm.createDirectory(at: prefix.appendingPathComponent("drive_c/AirmaiDX/Writable/options"), withIntermediateDirectories: true)
        }
        // Freeze the recovered baseline before writing any temporary launch values.
        let baseline = library.root.appendingPathComponent(id.uuidString).appendingPathComponent(HDDLibrary.importedSegatoolsName)
        if !fm.fileExists(atPath: baseline.path) {
            try Data(imported.utf8).write(to: baseline, options: .atomic)
        }
        // Validate everything before changing any managed configuration.
        for (name, text) in configs {
            guard let destination = layout.files[name] else { throw HDDLaunchError.missingFile(name) }
            try fm.copyItem(at: destination, to: session.appendingPathComponent(name + ".before"))
            // Windows INI APIs reliably recognize UTF-16LE with a BOM.
            let data = name.hasSuffix(".ini") ? Data([0xff, 0xfe]) + text.data(using: .utf16LittleEndian)! : Data(text.utf8)
            try data.write(to: destination, options: .atomic)
        }
        let mounts = prefix.appendingPathComponent("drive_c/AirmaiDX")
        try fm.createDirectory(at: mounts, withIntermediateDirectories: true)
        for (name, target) in [("HDD", hdd), ("Session", session)] {
            let mapping = mounts.appendingPathComponent(name)
            if (try? fm.destinationOfSymbolicLink(atPath: mapping.path)) != nil { try fm.removeItem(at: mapping) }
            else if fm.fileExists(atPath: mapping.path) { throw HDDLaunchError.unsafePath }
            try fm.createSymbolicLink(at: mapping, withDestinationURL: target)
        }
        return PreparedHDDLaunch(game: game, prefix: prefix, package: package, windowsPackage: windowsPackage,
                                 session: session, network: network, networkSource: networkSource)
    }

    public func hadLowMemoryExit(id: UUID) -> Bool {
        let sessions = runtimeRoot.appendingPathComponent(id.uuidString).appendingPathComponent("Sessions")
        let key = URLResourceKey.contentModificationDateKey
        let reports = (try? FileManager.default.contentsOfDirectory(at: sessions, includingPropertiesForKeys: nil))?
            .map { $0.appendingPathComponent("runtime-result.json") }
            .compactMap { url -> (URL, Date)? in
                guard let date = (try? url.resourceValues(forKeys: [key]))?.contentModificationDate else { return nil }
                return (url, date)
            } ?? []
        guard let latest = reports.max(by: { $0.1 < $1.1 }),
              let bytes = try? Data(contentsOf: latest.0),
              let report = (try? JSONSerialization.jsonObject(with: bytes)) as? [String: Any] else { return false }
        return Self.requiresLowerMemoryPreset(report)
    }

    static func requiresLowerMemoryPreset(_ report: [String: Any]) -> Bool {
        if report["stabilityPreset"] as? String == "minimum" { return true }
        let didNotFinishCleanly = report["running"] as? Bool == true ||
            (report["windowsExitCode"] as? String).map({ $0 != "0x00000000" }) == true ||
            (report["exitCode"] as? Int32 ?? 0) != 0
        // Enough physical memory can remain when contiguous process addresses
        // are gone. Use the allocator evidence even at a high RAM low-water mark.
        if didNotFinishCleanly, report["addressSpaceExhausted"] as? Bool == true { return true }
        // A closed process may return memory before the final report is saved.
        // Use the recorded low-water mark and keep a clean Windows exit distinct.
        guard didNotFinishCleanly, report["stabilityPreset"] as? String == "compact",
              (report["frames"] as? UInt64 ?? 0) > 0,
              let host = report["host"] as? [String: Any],
              let remaining = (host["minimumHeadroomBytes"] ?? host["memoryHeadroomBytes"]) as? UInt64,
              remaining > 0, remaining < 384 * 1024 * 1024 else { return false }
        return true
    }

}

/// Read-only compatibility checks shared by the import transaction and by launches
/// of existing imports. All guest paths are resolved inside the authorized copy.
struct HDDRuntimeLayout {
    static let windowsHDDRoot = "C:\\AirmaiDX\\HDD"

    let files: [String: URL]
    let configs: [String: String]
    let vfs: [String: URL]
    let needsIO4: Bool

    init(package packageURL: URL, hdd hddURL: URL, overrides: [String: String] = [:]) throws {
        let fm = FileManager.default
        let package = packageURL.resolvingSymlinksInPath().standardizedFileURL
        let hdd = hddURL.resolvingSymlinksInPath().standardizedFileURL
        let contents = try fm.contentsOfDirectory(at: package, includingPropertiesForKeys: [.isRegularFileKey])
        let indexed = Dictionary(grouping: contents, by: { $0.lastPathComponent.lowercased() })
        func file(_ name: String) throws -> URL {
            let matches = indexed[name.lowercased()] ?? []
            guard matches.count <= 1 else { throw HDDLaunchError.ambiguousFile(name) }
            guard let file = matches.first, try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else {
                throw HDDLaunchError.missingFile(name)
            }
            guard file.resolvingSymlinksInPath().standardizedFileURL.path.hasPrefix(hdd.path + "/") else {
                throw HDDLaunchError.unsafePath
            }
            return file
        }

        for name in ["Sinmai.exe", "UnityPlayer.dll", "amdaemon.exe", "inject.exe", "mai2hook.dll"] {
            let binary = try file(name)
            do { try HDDValidator.validateX64(at: binary) }
            catch { throw HDDLaunchError.unsupportedBinary(name) }
        }
        var dataDirectory: ObjCBool = false
        guard fm.fileExists(atPath: package.appendingPathComponent("Sinmai_Data").path, isDirectory: &dataDirectory), dataDirectory.boolValue else {
            throw HDDLaunchError.missingFile("Sinmai_Data")
        }
        // Check the Mono/Unity payload before launching Windows. A successful
        // file-provider copy can still contain empty required directories.
        func nestedFile(_ relative: String) throws -> URL {
            var current = package
            for part in relative.split(separator: "/") {
                let children = try fm.contentsOfDirectory(at: current, includingPropertiesForKeys: nil)
                let matches = children.filter { $0.lastPathComponent.caseInsensitiveCompare(String(part)) == .orderedSame }
                guard matches.count <= 1 else { throw HDDLaunchError.ambiguousFile(relative) }
                guard let next = matches.first else { throw HDDLaunchError.missingFile(relative) }
                current = next.resolvingSymlinksInPath().standardizedFileURL
                guard current.path.hasPrefix(hdd.path + "/") else { throw HDDLaunchError.unsafePath }
            }
            let values = try current.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { throw HDDLaunchError.missingFile(relative) }
            return current
        }
        for name in ["Sinmai_Data/Managed/Assembly-CSharp.dll", "Sinmai_Data/Managed/mscorlib.dll",
                     "Sinmai_Data/Resources/unity default resources", "Sinmai_Data/Resources/unity_builtin_extra",
                     "am_resources/error.japanese.dll"] { _ = try nestedFile(name) }
        // MonoBleedingEdge is the Unity 2018+ layout; older Unity has Mono.
        let mono = indexed["monobleedingedge"] != nil ? "MonoBleedingEdge" : "Mono"
        _ = try nestedFile(mono + "/EmbedRuntime/mono-2.0-bdwgc.dll")
        // Only require the stock A000 sound bank when that distribution has A000.
        let assets = package.appendingPathComponent("Sinmai_Data/StreamingAssets")
        if let names = try? fm.contentsOfDirectory(atPath: assets.path), names.contains(where: { $0.lowercased() == "a000" }) {
            _ = try nestedFile("Sinmai_Data/StreamingAssets/A000/SoundData/Mai2.acf")
        }
        let requiredConfigs = ["segatools.ini", "mai2.ini", "config_common.json", "config_client.json", "config_server.json"]
            + (indexed["config_hook.json"] != nil ? ["config_hook.json"] : [])
        var paths: [String: URL] = [:], texts: [String: String] = [:], io4 = false
        for name in requiredConfigs {
            let url = try file(name)
            paths[name] = url
            let text: String
            if let override = overrides[name], !override.isEmpty { text = override }
            else {
                let data = try Data(contentsOf: url)
                guard let decoded = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
                    throw HDDLaunchError.unreadableConfiguration(name)
                }
                text = decoded
            }
            guard !text.contains("\0") else { throw HDDLaunchError.unreadableConfiguration(name) }
            if name.hasSuffix(".json") {
                guard let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
                    throw HDDLaunchError.unreadableConfiguration(name)
                }
                if name == "config_common.json", let usb = json["usb_io"] as? [String: Any],
                   usb["enable"] as? Bool == true, let nodes = usb["node"] as? [[String: Any]] {
                    io4 = nodes.contains { ($0["id"] as? Int) == 0 }
                }
            }
            texts[name] = text
        }
        func insideHDD(_ url: URL) -> Bool {
            url.path == hdd.path || url.path.hasPrefix(hdd.path + "/")
        }

        // Resolve each Windows path component using the actual directory casing.
        // An explicit VFS path also needs to survive the next launch, after we
        // rewrite it to the absolute path in the managed Wine mount.
        func directory(at base: URL, relativePath: String) throws -> URL? {
            var current = base
            guard insideHDD(current) else { return nil }
            for component in relativePath.split(separator: "/") {
                if component == "." { continue }
                if component == ".." {
                    guard current.path != hdd.path else { return nil }
                    current.deleteLastPathComponent()
                } else {
                    guard !component.contains(":") else { return nil }
                    let entries = (try? fm.contentsOfDirectory(at: current, includingPropertiesForKeys: nil)) ?? []
                    let matches = entries.filter { $0.lastPathComponent.lowercased() == component.lowercased() }
                    guard matches.count <= 1 else { throw HDDLaunchError.ambiguousFile(String(component)) }
                    guard let match = matches.first else { return nil }
                    current = match.resolvingSymlinksInPath().standardizedFileURL
                }
                guard insideHDD(current) else { return nil }
                var isDirectory: ObjCBool = false
                guard fm.fileExists(atPath: current.path, isDirectory: &isDirectory), isDirectory.boolValue else { return nil }
            }
            return current
        }

        guard let playerData = try directory(at: package, relativePath: "Sinmai_Data"), playerData != package else {
            throw HDDLaunchError.missingFile("Sinmai_Data")
        }
        let seg = SettingsDocument(text: texts["segatools.ini", default: ""])
        let managedPrefix = Self.windowsHDDRoot.replacingOccurrences(of: "\\", with: "/") + "/"
        var resolvedVFS: [String: URL] = [:]
        for (key, names) in [("amfs", ["amfs"]), ("appdata", ["appdata"]), ("option", ["options", "option"])] {
            var configured = seg.value(section: "vfs", key: key).trimmingCharacters(in: .whitespacesAndNewlines)
            if configured.hasPrefix("\""), configured.hasSuffix("\""), configured.count >= 2 {
                configured = String(configured.dropFirst().dropLast())
            }
            configured = configured.replacingOccurrences(of: "\\", with: "/")
            var resolved: URL?
            if configured.lowercased().hasPrefix(managedPrefix.lowercased()) {
                resolved = try directory(at: hdd, relativePath: String(configured.dropFirst(managedPrefix.count)))
            } else if !configured.isEmpty, !configured.contains(":"), !configured.hasPrefix("/") {
                resolved = try directory(at: package, relativePath: configured)
            }
            if resolved?.path == hdd.path { resolved = nil }
            if resolved == nil {
                search: for base in [package, package.deletingLastPathComponent(), hdd] {
                    for name in names {
                        if let match = try directory(at: base, relativePath: name) {
                            resolved = match
                            break search
                        }
                    }
                }
            }
            if let resolved { resolvedVFS[key] = resolved }
            else if key != "option" { throw HDDLaunchError.missingFile("vfs.\(key)") }
        }
        self.files = paths
        self.configs = texts
        self.vfs = resolvedVFS
        self.needsIO4 = io4
    }
}
