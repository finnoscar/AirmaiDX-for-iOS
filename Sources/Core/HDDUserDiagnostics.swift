import Foundation

/// Export only structured values we produce. Guest logs, paths, INI, credentials and card data are never copied.
public struct HDDUserDiagnostics: Codable, Sendable {
    public struct Entry: Codable, Sendable {
        public let timestamp: Date
        public let state: String
        public let details: [String: String]
    }

    public private(set) var entries: [Entry] = []

    public init() {}

    public mutating func append(_ state: String, details: [String: String] = [:], at timestamp: Date = Date()) {
        entries.append(Entry(timestamp: timestamp, state: state, details: details))
        if entries.count > 32 { entries.removeFirst(entries.count - 32) }
    }

    public mutating func refresh(_ state: String, details: [String: String], at timestamp: Date = Date()) {
        if entries.last?.state == state { entries.removeLast() }
        append(state, details: details, at: timestamp)
    }

    public static func networkChecks(_ raw: String) -> [String: String] {
        let keys: Set = ["lan", "wan", "auth", "aime", "IpAddress", "Gateway", "LanDns", "Hops", "LineType", "AllnetAuth", "Aime"]
        let values: Set = ["True", "False", "Done/Good", "Done/Bad", "Busy/None", "Busy/Bad", "Busy/Good", "None/None", "Done/None"]
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ";").reduce(into: [:]) { result, field in
            let pair = field.split(separator: "=", maxSplits: 1).map(String.init)
            if pair.count == 2, keys.contains(pair[0]), values.contains(pair[1]) { result[pair[0]] = pair[1] }
        }
    }

    public static func daemonChecks(_ raw: String) -> [String: String] {
        raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ";").reduce(into: [:]) { result, field in
            let pair = field.split(separator: "=", maxSplits: 1)
            guard pair.count == 2 else { return }
            let key = String(pair[0]), value = String(pair[1])
            if ["ready", "occurred"].contains(key), ["True", "False"].contains(value) {
                result[key] = value
            } else if ["number", "subNumber"].contains(key), let number = UInt32(value) {
                result[key] = String(number)
            }
        }
    }

    public static func sawRepeatedAddressSpaceExhaustion(in wineLog: Data) -> Bool {
        // A single refused allocation may be retried successfully. Require
        // two full map scans, not a generic ENOMEM or a JIT signal.
        let marker = Data("\n[mmap-place] ml1027 NO GAP FITS size=".utf8)
        guard let first = wineLog.range(of: marker) else { return false }
        return wineLog.range(of: marker, in: first.upperBound..<wineLog.endIndex) != nil
    }

    public static func failure(_ error: Error) -> [String: String] {
        let files: Set = ["Sinmai.exe", "Sinmai_Data", "UnityPlayer.dll", "amdaemon.exe", "inject.exe", "mai2hook.dll", "segatools.ini", "mai2.ini", "config_common.json", "config_client.json", "config_server.json", "vfs.amfs", "vfs.appdata", "vfs.option", "AirmaiGameLauncher.exe"]
        func detail(_ reason: String, _ item: String? = nil) -> [String: String] {
            if let item, files.contains(item) { return ["reason": reason, "requiredItem": item] }
            return ["reason": reason]
        }
        switch error {
        case let error as HDDLaunchError:
            switch error {
            case .missingFile(let name): return detail("missingFile", name)
            case .ambiguousFile(let name): return detail("ambiguousFile", name)
            case .unsupportedBinary(let name): return detail("unsupportedBinary", name)
            case .unreadableConfiguration(let name): return detail("unreadableConfiguration", name)
            default: return detail("launchLayoutRejected")
            }
        case let error as HDDValidationError:
            switch error {
            case .missingExecutable: return detail("missingFile", "Sinmai.exe")
            case .missingUnityPlayer: return detail("missingFile", "UnityPlayer.dll")
            case .unsupportedExecutable: return detail("unsupportedBinary", "Sinmai.exe")
            default: return detail("packageLayoutRejected")
            }
        case let error as HDDLibraryError:
            switch error {
            case .insufficientSpace(let bytes): return ["reason": "insufficientSpace", "requiredBytes": String(bytes)]
            case .fileCopyFailed(_, let posix): return ["reason": "fileCopyFailed", "posixCode": String(posix.code.rawValue)]
            case .missingCopy: return detail("missingManagedCopy")
            case .symbolicLink: return detail("symbolicLink")
            case .unsupportedFile: return detail("unsupportedFile")
            }
        case is ConfigurationError: return detail("invalidConfiguration")
        case is CancellationError: return detail("cancelled")
        default:
            let ns = error as NSError
            let domain = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSURLErrorDomain].contains(ns.domain) ? ns.domain : "other"
            return ["reason": "systemError", "domain": domain, "code": String(ns.code)]
        }
    }
}
