import Foundation

/// The effective Segatools endpoints and machine identity for a single launch.
public struct HDDNetworkProfile: Sendable {
    public let gameHost: String
    public let aimeHost: String
    private let keychip: String

    public init(_ document: SettingsDocument) {
        let fallback = document.windowsINIValue(section: "dns", key: "default") ?? ""
        func endpoint(_ key: String) -> String {
            Self.hostname(document.windowsINIValue(section: "dns", key: key) ?? fallback)
        }
        gameHost = endpoint("startup")
        aimeHost = endpoint("AimeDB")
        let enabled = !["0", "false"].contains(document.windowsINIValue(section: "keychip", key: "enable")?.lowercased() ?? "")
        keychip = enabled ? document.windowsINIValue(section: "keychip", key: "id") ?? "" : ""
    }

    public var hasMachineID: Bool { Self.validMachineID(keychip) }
    public var hasInvalidMachineID: Bool { !keychip.isEmpty && !hasMachineID }
    public var hasServerAddresses: Bool { !gameHost.isEmpty && !aimeHost.isEmpty }
    public var maskedMachineID: String? {
        guard hasMachineID else { return nil }
        return keychip.count > 4 ? "••••" + keychip.suffix(4) : "••••"
    }

    /// Offer only fields from this HDD. Returning nil means there is no
    /// configuration gap to guide the user through, not that the server works.
    public func launchSetup(for settings: NetworkSettings) -> NetworkSettings? {
        if settings.enabled {
            guard !canLaunchWithCurrentSettings(settings) else { return nil }
            var draft = settings
            if !hasServerAddresses { draft.useHDDServerAddresses = false }
            return draft
        }
        guard !hasMachineID || !hasServerAddresses else { return nil }
        var draft = settings
        draft.enabled = true
        draft.useHDDServerAddresses = hasServerAddresses
        draft.keychipID = hasMachineID ? keychip : ""
        draft.defaultHost = gameHost
        draft.aimeDBHost = aimeHost
        return draft
    }

    public func canLaunchWithCurrentSettings(_ settings: NetworkSettings) -> Bool {
        // Missing or intentionally disabled identity is allowed at launch;
        // a malformed active ID is rejected by HDDLaunchPreparation.
        if !settings.enabled { return !hasInvalidMachineID }
        return (settings.useHDDServerAddresses != true || hasServerAddresses) && (try? settings.validateManualFields()) != nil
    }

    // Preserve every unrelated INI setting. Only recover identity and the
    // corresponding endpoints changed by older launchers.
    public static func restoringImportedSettings(in text: String, from imported: String) -> String {
        var document = SettingsDocument(text: text)
        let source = SettingsDocument(text: imported)
        for (section, keys) in [("dns", ["default", "startup", "aimeDB"]), ("keychip", ["enable", "id", "gameID"])] {
            for key in keys {
                let value = source.windowsINIValue(section: section, key: key)
                document.setWindowsINIValue(section: section, key: key, value: value)
            }
        }
        return document.text
    }

    static func hostname(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let host = trimmed.hasSuffix(".") ? String(trimmed.dropLast()) : trimmed
        guard !host.isEmpty, host.utf8.count <= 253,
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.first != "-" && label.last != "-" &&
                      label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return "" }
        return host
    }

    static func validMachineID(_ value: String) -> Bool {
        value.range(of: #"\A[A-Za-z0-9][A-Za-z0-9-]{0,15}\z"#, options: .regularExpression) != nil &&
            !["none", "null", "unset", "default", "changeme", "invalid"].contains(value.lowercased()) &&
            value.contains { $0 != "0" && $0 != "-" }
    }

    static func apply(_ settings: NetworkSettings, to document: inout SettingsDocument) -> String {
        if settings.enabled {
            if settings.useHDDServerAddresses == true {
                document.setWindowsINIValue(section: "keychip", key: "id", value: settings.keychipID)
                document.setWindowsINIValue(section: "keychip", key: "enable", value: "1")
                return "manual"
            }
            let previous = Self(document)
            let replacement = hostname(settings.defaultHost)
            document.setWindowsINIValue(section: "dns", key: "default", value: replacement)
            document.setWindowsINIValue(section: "dns", key: "AimeDB", value: hostname(settings.aimeDBHost))
            // A package may pin Startup independently of Default. A manual switch to another
            // route must not leave authentication targeting the imported service.
            if document.windowsINIValue(section: "dns", key: "startup") != nil &&
                (previous.gameHost != replacement || previous.aimeHost != hostname(settings.aimeDBHost)) {
                document.setWindowsINIValue(section: "dns", key: "startup", value: replacement)
            }
            document.setWindowsINIValue(section: "keychip", key: "id", value: settings.keychipID)
            document.setWindowsINIValue(section: "keychip", key: "enable", value: "1")
            return "manual"
        }
        return "package"
    }
}
