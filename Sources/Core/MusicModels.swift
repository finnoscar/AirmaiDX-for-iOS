import Foundation

// Metadata model shared with the Mac chart manager.
public struct MusicItem: Codable, Identifiable, Hashable, Sendable {
    public var id: String
    public var musicID: Int
    public var title: String
    public var artist: String
    public var genre: String
    public var genreID: Int
    public var version: String
    public var versionID: Int
    public var directory: String
    public var xmlPath: String
    public var charts: [ChartItem]
    public var problems: [String]
    public var source: String = ""
    public var bpm: String?
    public var sortName: String?
    public var isDoubleUtage: Bool = false
    public var assets: [MusicAsset] = []
    public var longMusic: Bool?
    public var versionValue: Int?

    public var number: String { String(format: "%06d", musicID) }
    public var kind: String { musicID >= 100_000 ? "宴" : musicID >= 10_000 ? "DX" : "标准" }
    public func difficultyName(_ chart: ChartItem) -> String {
        kind == "宴" && chart.id == 0 ? MusicText.text("宴谱") : MusicText.text(chart.name)
    }
}

public struct ChartItem: Codable, Identifiable, Hashable, Sendable {
    public var id: Int
    public var level: String
    public var designer: String
    public var path: String
    public var enabled: Bool
    public var maxNotes: Int?
    public var displayLevelID: Int?

    public var displayLevel: String {
        if let id = displayLevelID, id >= 0 {
            return id < 7 ? String(id) : String((id + 7) / 2) + (id.isMultiple(of: 2) ? "+" : "")
        }
        guard let value = Double(level), value.isFinite, value >= 0 else { return level }
        let whole = Int(value)
        return String(whole) + (whole >= 7 && value - Double(whole) >= 0.6999 ? "+" : "")
    }

    public var name: String {
        let names = ["BASIC", "ADVANCED", "EXPERT", "MASTER", "Re:MASTER", "宴"]
        return id < names.count ? names[id] : MusicText.format("难度 %lld", id + 1)
    }
}

public struct MusicAsset: Codable, Hashable, Identifiable, Sendable {
    public var kind: String
    public var path: String
    public var id: String { path }
}

public struct MusicReadIssue: Hashable, Identifiable, Sendable {
    public var path: String
    public var message: String
    public var id: String { path }
}

public struct MusicCatalog: Sendable {
    public var items: [MusicItem]
    public var readIssues: [MusicReadIssue]
    public var genres: [MusicDefinition]
    public var versions: [MusicDefinition]
    public init(items: [MusicItem] = [], readIssues: [MusicReadIssue] = [], genres: [MusicDefinition] = [], versions: [MusicDefinition] = []) {
        self.items = items
        self.readIssues = readIssues
        self.genres = genres
        self.versions = versions
    }
}

public struct MusicDefinition: Identifiable, Hashable, Sendable {
    public var id: Int
    public var name: String
    public init(id: Int, name: String) { self.id = id; self.name = name }
}


public enum MusicLibraryError: LocalizedError {
    case message(String)
    public var errorDescription: String? {
        switch self { case .message(let text): MusicText.text(text) }
    }
}

public enum MusicText {
    public static func text(_ key: String) -> String {
        String(localized: String.LocalizationValue(key), bundle: .main)
    }
    public static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: Locale.current, arguments: arguments)
    }
}
