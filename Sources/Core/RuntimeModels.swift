import Foundation

public enum RuntimeReadiness: String, Codable, Sendable {
    case notPrepared
    case preparing
    case ready
    case failed
}

public enum JITMethod: String, Codable, CaseIterable, Sendable {
    case builtIn = "内置 StikJIT"
    case stikDebug = "StikDebug"
    case waitForDebugger = "等待调试器"
}

public enum DisplayMode: String, Codable, CaseIterable, Sendable {
    case fit = "完整显示"
    case fill = "填满屏幕"
    case stretch = "拉伸填满"
}

public enum FrameRateLimit: Int, Codable, CaseIterable, Sendable {
    case sixty = 60
    case ninety = 90
    case oneTwenty = 120
}

public enum DisplayTarget: String, Codable, CaseIterable, Sendable {
    case automatic = "自动选择"
    case device = "本机屏幕"
    case external = "外接屏幕"
    case duoPrimary = "Duo 主屏"
    case duoCompanion = "Duo 副屏"
}

public enum DuoLayoutMode: String, Codable, CaseIterable, Sendable {
    case automatic = "自动适配"
    case gameAndControls = "游戏与触控分区"
    case gameOnly = "仅游戏画面"
    case controlsOnly = "仅触控与读卡"
}

public struct RenderSettings: Codable, Equatable, Sendable {
    public var width = 1080
    public var height = 1920
    public var mode: DisplayMode = .fill
    public var frameRate: FrameRateLimit = .sixty
    public var performanceOverlay = false
    public var verticalSync = true
    public var renderScale = 1.0
    public var target: DisplayTarget = .automatic
    public var externalRotation: ExternalDisplayRotation?
    public var externalFit: DisplayMode?
    public var duoLayout: DuoLayoutMode = .automatic
    public var fullScreen = true
    public var preserveAspectRatio = true
    // Optional for settings written by older versions. Missing means automatic.
    public var automaticMobileStability: Bool?
    public var usesAutomaticMobileStability: Bool {
        get { automaticMobileStability ?? true }
        set { automaticMobileStability = newValue }
    }

    public func mobileResolution(memoryBudget: UInt64, recovering: Bool) -> (width: Int, height: Int, preset: String) {
        let gibibyte: UInt64 = 1024 * 1024 * 1024
        guard usesAutomaticMobileStability else { return (width, height, "manual") }
        guard recovering || memoryBudget == 0 || memoryBudget < 8 * gibibyte else { return (width, height, "default") }
        let limits = recovering ? (576, 1024) : (720, 1280)
        let scale = min(1, Double(limits.0) / Double(min(width, height)), Double(limits.1) / Double(max(width, height)))
        guard scale < 1 else { return (width, height, "default") }
        return (Int(Double(width) * scale / 2) * 2, Int(Double(height) * scale / 2) * 2, recovering ? "minimum" : "compact")
    }

    public init() {}
}

public struct NetworkSettings: Codable, Equatable, Sendable {
    /// Use the saved manual profile instead of automatic per-service selection.
    public var enabled = false
    public var defaultHost = ""
    public var aimeDBHost = ""
    public var keychipID = ""
    public var useHDDServerAddresses: Bool?
    public var transportCompatibility = true
    public var interfaceName = ""
    public init() {}

    public func validateManualFields() throws {
        guard keychipID.range(of: #"\A[A-Z][0-9]{3}-[0-9]{11}\z"#, options: .regularExpression) != nil else {
            throw ConfigurationError.invalidKeychip
        }
        if useHDDServerAddresses == true { return }
        guard !HDDNetworkProfile.hostname(defaultHost).isEmpty,
              !HDDNetworkProfile.hostname(aimeDBHost).isEmpty else { throw ConfigurationError.invalidHost }
    }
}

public struct CabinetSettings: Codable, Equatable, Sendable {
    public var hdxEnabled = true
    public var adxEnabled = true
    public var touchEnabled = true
    public var ledEnabled = true
    public var cardReaderEnabled = true
    public var coreNFCEnabled = true
    public var keyboardFallback = true
    public var keyboardMap: CabinetKeyMap?
    public var dummyTouchPanel = false
    public var touchSensitivity = 1.0
    public init() {}
}

public struct GameCompatibilitySettings: Codable, Equatable, Sendable {
    public var enableMelonLoader = true
    public var enableAquaMai = true
    public var enableSegatools = true
    public var guestMode = true
    /// Applied to the disposable session copy, so imported HDD data stays untouched.
    public var freePlay = true
    public var locale = "ja-JP"
    public var audioLatencyMilliseconds = 20
    public var wineDebugChannels = "-all"
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case enableMelonLoader, enableAquaMai, enableSegatools, guestMode, freePlay
        case locale, audioLatencyMilliseconds, wineDebugChannels
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enableMelonLoader = try values.decode(Bool.self, forKey: .enableMelonLoader)
        enableAquaMai = try values.decode(Bool.self, forKey: .enableAquaMai)
        enableSegatools = try values.decode(Bool.self, forKey: .enableSegatools)
        guestMode = try values.decode(Bool.self, forKey: .guestMode)
        freePlay = try values.decodeIfPresent(Bool.self, forKey: .freePlay) ?? true
        locale = try values.decode(String.self, forKey: .locale)
        audioLatencyMilliseconds = try values.decode(Int.self, forKey: .audioLatencyMilliseconds)
        wineDebugChannels = try values.decode(String.self, forKey: .wineDebugChannels)
    }
}

public struct JITSettings: Codable, Equatable, Sendable {
    public var method: JITMethod = .builtIn
    public var forceUniversalScript = false
    public var pairingFileImported = false
    public var readiness: RuntimeReadiness = .notPrepared
    public init() {}
}

public struct AirmaiConfiguration: Codable, Equatable, Sendable {
    public var render = RenderSettings()
    public var network = NetworkSettings()
    public var compatibility = GameCompatibilitySettings()
    public var cabinet = CabinetSettings()
    public var jit = JITSettings()
    public init() {}

    public func validated() throws -> AirmaiConfiguration {
        guard (360...4320).contains(render.width), (640...7680).contains(render.height) else {
            throw ConfigurationError.invalidResolution
        }
        guard (0.5...2.0).contains(render.renderScale) else { throw ConfigurationError.invalidRenderScale }
        guard (5...200).contains(compatibility.audioLatencyMilliseconds) else { throw ConfigurationError.invalidAudioLatency }
        guard (0.25...2.0).contains(cabinet.touchSensitivity) else { throw ConfigurationError.invalidTouchSensitivity }
        if network.enabled { try network.validateManualFields() }
        return self
    }

}

public enum ConfigurationError: LocalizedError, Equatable {
    case invalidResolution
    case invalidRenderScale
    case invalidAudioLatency
    case invalidTouchSensitivity
    case invalidKeychip
    case invalidHost

    public var errorDescription: String? {
        switch self {
        case .invalidResolution: return String(localized: "渲染分辨率超出支持范围。")
        case .invalidRenderScale: return String(localized: "渲染比例必须在 50% 到 200% 之间。")
        case .invalidAudioLatency: return String(localized: "音频延迟必须在 5 到 200 毫秒之间。")
        case .invalidTouchSensitivity: return String(localized: "触控灵敏度必须在 25% 到 200% 之间。")
        case .invalidKeychip: return String(localized: "KeyChip ID 无效。请在机台配置中原样填写有效的 ID。")
        case .invalidHost: return String(localized: "服务器主机名格式不正确。")
        }
    }
}

/// Line-preserving INI/TOML scalar editor used by the native configuration UI.
/// Unknown keys, comments and ordering are kept intact.

/// A line-preserving editor for INI/TOML scalar settings. Unknown lines, duplicate
/// keys and comments survive. The worker preserves the original file encoding.
public struct SettingsDocument: Sendable {
    public struct Entry: Identifiable, Hashable, Sendable {
        public var id: Int { line }
        public var line: Int
        public var section: String
        public var key: String
        public var value: String
        public var commented: Bool
        public var help: String
        public var isBoolean: Bool {
            ["true", "false"].contains(value.lowercased())
            || (["0", "1"].contains(value) && ["enable", "disabled", "dummy", "fullscreen", "use", "freeplay"].contains { key.lowercased().contains($0) })
        }
        public var boolValue: Bool { ["1", "true"].contains(value.lowercased()) }
        public var displayValue: String {
            if value.hasPrefix("\""), value.hasSuffix("\""), value.count > 1 {
                return String(value.dropFirst().dropLast())
            }
            return value
        }
    }
    public struct Section: Identifiable, Hashable, Sendable {
        public var id: String { "\(line):\(name)" }
        public var name: String
        public var line: Int
        public var commented: Bool
        public var help: String
        public var entries: [Entry]
    }
    public private(set) var lines: [String]
    private var newline: String
    public var isTOML: Bool
    public init(text: String, isTOML: Bool = false) {
        self.isTOML = isTOML
        newline = text.contains("\r\n") ? "\r\n" : "\n"
        lines = text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }
    public var text: String { lines.joined(separator: newline) }
    public var sections: [Section] {
        var sections = [Section(name: "", line: -1, commented: false, help: "", entries: [])]
        var comments: [String] = []
        var multilineDelimiter: String?
        for (i, raw) in lines.enumerated() {
            if let delimiter = multilineDelimiter {
                if raw.contains(delimiter) { multilineDelimiter = nil }
                continue
            }
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { comments = []; continue }
            var body = trimmed
            let commented = body.hasPrefix("#") || body.hasPrefix(";")
            if commented { body = String(body.dropFirst()).trimmingCharacters(in: .whitespaces) }
            if body.hasPrefix("["), let end = body.firstIndex(of: "]") {
                let name = String(body[body.index(after: body.startIndex)..<end])
                sections.append(Section(name: name, line: i, commented: commented, help: comments.joined(separator: "\n"), entries: []))
                comments = []; continue
            }
            if let eq = body.firstIndex(of: "="), !body.hasPrefix("#") {
                let key = body[..<eq].trimmingCharacters(in: .whitespaces)
                if !key.isEmpty, key.rangeOfCharacter(from: .whitespaces) == nil {
                    let value = scalarAndComment(String(body[body.index(after: eq)...])).value
                    if isTOML && !commented {
                        for delimiter in ["\"\"\"", "'''"] where value.hasPrefix(delimiter) {
                            if !String(value.dropFirst(3)).contains(delimiter) { multilineDelimiter = delimiter }
                        }
                    }
                    sections[sections.count-1].entries.append(Entry(line: i, section: sections.last!.name, key: key, value: value, commented: commented, help: comments.joined(separator: "\n")))
                    comments = []; continue
                }
            }
            if commented { comments.append(body.trimmingCharacters(in: CharacterSet(charactersIn: "# "))) }
            else { comments = [] }
        }
        return sections.filter { $0.line >= 0 || !$0.entries.isEmpty }
    }
    private func scalarAndComment(_ text: String) -> (value: String, comment: String) {
        var quote: Character?
        var escaped = false
        for index in text.indices {
            let char = text[index]
            if escaped { escaped = false; continue }
            if quote == "\"" && char == "\\" { escaped = true; continue }
            if let current = quote {
                if char == current { quote = nil }
            } else if char == "\"" || char == "'" {
                quote = char
            } else if char == "#" || (!isTOML && char == ";") {
                let before = String(text[..<index])
                let value = before.trimmingCharacters(in: .whitespaces)
                return (value, String(before.reversed().prefix(while: { $0.isWhitespace }).reversed()) + String(text[index...]))
            }
        }
        return (text.trimmingCharacters(in: .whitespaces), "")
    }
    public mutating func set(_ entry: Entry, value: String, active: Bool = true) {
        guard lines.indices.contains(entry.line), !value.contains("\n"), !value.contains("\r") else { return }
        // A live TOML key below a commented header belongs to the previous
        // table. Refuse that edit until the caller enables the section.
        if isTOML && active && sections.contains(where: { $0.name == entry.section && $0.commented }) { return }
        let raw = lines[entry.line]
        let prefix = String(raw.prefix { $0 == " " || $0 == "\t" })
        let suffix = raw.firstIndex(of: "=").map { scalarAndComment(String(raw[raw.index(after: $0)...])).comment } ?? ""
        lines[entry.line] = prefix + (active ? "" : isTOML ? "#" : ";") + entry.key + " = " + value + suffix
    }
    public mutating func set(section: String, key: String, value: String) {
        guard ![section, key, value].contains(where: { $0.contains("\n") || $0.contains("\r") }) else { return }
        if let found = sections.last(where: { !$0.commented && $0.name.caseInsensitiveCompare(section) == .orderedSame }) {
            if isTOML && found.commented { return }
            if let e = found.entries.last(where: { $0.key.caseInsensitiveCompare(key) == .orderedSame && !$0.commented }) {
                set(e, value: value); return
            }
            let next = sections.first { $0.line > found.line }?.line ?? (lines.last == "" ? max(0, lines.count - 1) : lines.count)
            lines.insert(key + " = " + value, at: next); return
        }
        lines.append(contentsOf: ["", "[\(section)]", key + " = " + value])
    }

    /// Makes a TOML table active and clears a section-level Disabled flag while
    /// preserving the user's other keys and comments in the session copy.
    public mutating func enableTOMLSection(_ section: String) {
        guard isTOML else { return }
        let matches = sections.indices.filter {
            sections[$0].name.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(section) == .orderedSame
        }
        guard let index = matches.first(where: { !sections[$0].commented }) ?? matches.first else {
            set(section: section, key: "Disabled", value: "false")
            return
        }
        let found = sections[index]
        if found.commented {
            let raw = lines[found.line]
            let leading = String(raw.prefix { $0 == " " || $0 == "\t" })
            lines[found.line] = leading + "[\(found.name)]"
        }
        let end = sections.dropFirst(index + 1).first?.line ?? lines.count
        // A Disabled key before the first active heading applies to the active
        // section before the commented one, so choose the table that follows it.
        let start = lines[(found.line + 1)..<end].firstIndex { raw in
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            return !trimmed.isEmpty && !trimmed.hasPrefix("#") && !trimmed.hasPrefix(";")
        } ?? found.line + 1
        for lineIndex in start..<end {
            let raw = lines[lineIndex]
            let trimmed = raw.trimmingCharacters(in: .whitespaces)
            guard !trimmed.hasPrefix("#"), !trimmed.hasPrefix(";"),
                  let equals = trimmed.firstIndex(of: "=") else { continue }
            let key = trimmed[..<equals].trimmingCharacters(in: .whitespaces)
            if key.caseInsensitiveCompare("Disabled") == .orderedSame {
                let leading = String(raw.prefix { $0 == " " || $0 == "\t" })
                lines[lineIndex] = leading + "Disabled = false"
            }
        }
    }
    public func value(section: String, key: String) -> String {
        sections.filter { !$0.commented && $0.name.caseInsensitiveCompare(section) == .orderedSame }
            .flatMap(\.entries).last { !$0.commented && $0.key.caseInsensitiveCompare(key) == .orderedSame }?.displayValue ?? ""
    }

    // GetPrivateProfileString uses the first section and the first key in it.
    // The editor still keeps all occurrences, including commented headings.
    private func windowsINISection(_ name: String) -> (entries: [Entry], nextLine: Int?)? {
        let parsed = sections
        guard let start = parsed.firstIndex(where: {
            !$0.commented && $0.name.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare(name) == .orderedSame
        }) else { return nil }
        let end = parsed[(start + 1)...].firstIndex { !$0.commented } ?? parsed.endIndex
        return (parsed[start..<end].flatMap(\.entries), end < parsed.endIndex ? parsed[end].line : nil)
    }

    func windowsINIValue(section: String, key: String) -> String? {
        windowsINISection(section)?.entries.first {
            !$0.commented && $0.key.caseInsensitiveCompare(key) == .orderedSame
        }?.displayValue
    }

    mutating func setWindowsINIValue(section: String, key: String, value: String?) {
        guard value?.rangeOfCharacter(from: .newlines) == nil else { return }
        guard let group = windowsINISection(section) else {
            if let value { set(section: section, key: key, value: value) }
            return
        }
        let entries = group.entries.filter { !$0.commented && $0.key.caseInsensitiveCompare(key) == .orderedSame }
        if let value {
            if let first = entries.first {
                if first.displayValue != value { set(first, value: value) }
            } else {
                let line = group.nextLine ?? (lines.last == "" ? lines.count - 1 : lines.count)
                lines.insert(key + " = " + value, at: line)
            }
        } else {
            // Removing the first entry must not make the next duplicate active.
            for entry in entries { set(entry, value: entry.value, active: false) }
        }
    }

    public mutating func setSectionEnabled(_ section: Section, enabled: Bool) {
        guard section.line >= 0, section.name != "General" else { return }
        if section.commented, lines.indices.contains(section.line) {
            let raw = lines[section.line]
            let indentation = String(raw.prefix { $0 == " " || $0 == "\t" })
            let body = raw.trimmingCharacters(in: .whitespaces)
            if enabled { lines[section.line] = indentation + body.dropFirst().trimmingCharacters(in: .whitespaces) }
            if !enabled { return }
        }
        set(section: section.name, key: "Disabled", value: enabled ? "false" : "true")
    }
}

public struct ImportedHDD: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public var name: String
    public var packagePath: String
    public var unityVersion: String?
    public var importedAt: Date
    public var hasMelonLoader: Bool
    public var hasAquaMai: Bool
    public var hasSegatools: Bool

    public init(id: UUID = UUID(), name: String, packagePath: String, unityVersion: String?, importedAt: Date = Date(), hasMelonLoader: Bool, hasAquaMai: Bool, hasSegatools: Bool) {
        self.id = id
        self.name = name
        self.packagePath = packagePath
        self.unityVersion = unityVersion
        self.importedAt = importedAt
        self.hasMelonLoader = hasMelonLoader
        self.hasAquaMai = hasAquaMai
        self.hasSegatools = hasSegatools
    }
}

