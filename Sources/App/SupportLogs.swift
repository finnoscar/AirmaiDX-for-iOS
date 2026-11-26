import Foundation
import AirmaiDXRuntimeCore

@MainActor
final class SupportLogs {
    static let shared = SupportLogs()
    enum Category: String, CaseIterable { case importing, setup, game }

    private let directory = URL.applicationSupportDirectory.appending(path: "AirmaiDX/Support", directoryHint: .isDirectory)
    private var tracks: [Category: HDDUserDiagnostics] = [:]
    private var previousFailures: [Category: HDDUserDiagnostics] = [:]
    private let writer = DispatchQueue(label: "com.airmai.diagnostics", qos: .utility)

    private nonisolated static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return encoder
    }

    private init() {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for category in Category.allCases {
            if let data = try? Data(contentsOf: file(for: category, previous: true)),
               let previous = try? decoder.decode(HDDUserDiagnostics.self, from: data) {
                previousFailures[category] = previous
            }
            if let data = try? Data(contentsOf: file(for: category)),
               var log = try? decoder.decode(HDDUserDiagnostics.self, from: data) {
                let terminal = ["finished", "failed", "interrupted", "ready", "needsSetup", "cancelled"]
                if let last = log.entries.last, !terminal.contains(last.state) { log.append("interrupted") }
                tracks[category] = log
            }
        }
    }

    func record(_ category: Category, _ state: String, details: [String: String] = [:],
                reset: Bool = false, updating: Bool = false) {
        if reset, let previous = tracks[category], let state = previous.entries.last?.state,
           state == "failed" || state == "interrupted" {
            previousFailures[category] = previous
            persist(previous, for: category, previous: true)
        }
        var trace = reset ? HDDUserDiagnostics() : tracks[category] ?? HDDUserDiagnostics()
        if updating { trace.refresh(state, details: details) }
        else { trace.append(state, details: details) }
        tracks[category] = trace
        persist(trace, for: category)
    }

    private func persist(_ trace: HDDUserDiagnostics, for category: Category, previous: Bool = false) {
        let directory = directory
        let destination = file(for: category, previous: previous)
        writer.async {
            guard let data = try? Self.makeEncoder().encode(trace) else { return }
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try? data.write(to: destination, options: .atomic)
        }
    }

    func prepareExport() throws -> URL {
        struct Report: Encodable {
            let schemaVersion = 1
            let generatedAt: Date
            let appVersion: String
            let appBuild: String
            let systemVersion: String
            let supportsOnDevicePairing: Bool
            let includesLocalConnection: Bool
            let signing: [String: String]
            let activity: [String: HDDUserDiagnostics]
            let previousFailures: [String: HDDUserDiagnostics]
        }
        let report = Report(generatedAt: Date(),
                            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "unknown",
                            appBuild: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "unknown",
                            systemVersion: ProcessInfo.processInfo.operatingSystemVersionString,
                            supportsOnDevicePairing: DeviceJITPairing.isSupported,
                            includesLocalConnection: JITLocalTunnel.isBundled,
                            signing: SigningCapabilities.current.diagnosticDetails,
                            activity: Dictionary(uniqueKeysWithValues: tracks.map { ($0.key.rawValue, $0.value) }),
                            previousFailures: Dictionary(uniqueKeysWithValues: previousFailures.map { ($0.key.rawValue, $0.value) }))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions.insert(.withFractionalSeconds)
        let stamp = formatter.string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let exports = URL.temporaryDirectory.appending(path: "AirmaiDX-Support", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: exports, withIntermediateDirectories: true)
        // Keep recently shared files available to the share sheet, and discard stale reports.
        if let existing = try? FileManager.default.contentsOfDirectory(at: exports, includingPropertiesForKeys: [.contentModificationDateKey]) {
            for old in existing {
                if let modified = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   Date().timeIntervalSince(modified) > 86_400 { try? FileManager.default.removeItem(at: old) }
            }
        }
        let url = exports.appending(path: "AirmaiDX-\(stamp).json")
        try Self.makeEncoder().encode(report).write(to: url, options: .atomic)
        return url
    }

    private func file(for category: Category, previous: Bool = false) -> URL {
        directory.appending(path: "\(category.rawValue)\(previous ? "-previous" : "").json")
    }
}
