import Foundation

/// Read-only presentation metadata. The imported file remains authoritative for keys and values.
struct ModHelp {
    struct Copy: Decodable {
        var title: [String: String]
        var help: [String: String]
    }
    struct Section: Decodable {
        var title: [String: String]
        var help: [String: String]
        var entries: [String: Copy]
        var alwaysEnabled: Bool?
    }
    private struct Catalog: Decodable { var sections: [String: Section] }
    private struct Translations: Decodable {
        var sections: [String: Copy]
        var fields: [String: [String: String]]
        var entryHelp: [String: [String: String]]
    }

    static let shared = ModHelp()
    private let catalog = load(Catalog.self, named: "AquaMaiMetadata")
    private let translations = load(Translations.self, named: "AquaMaiTranslations")

    private static func load<T: Decodable>(_ type: T.Type, named name: String) -> T? {
        guard let url = Bundle.main.url(forResource: name, withExtension: "json", subdirectory: "ModHelp"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private func language(for locale: Locale) -> String {
        switch locale.language.languageCode?.identifier {
        case "zh": "zh-Hans"
        case "ja": "ja"
        default: "en"
        }
    }

    private func value(_ overrides: [String: String]?, _ source: [String: String]?, language: String) -> String? {
        for candidate in [overrides?[language], source?[language], overrides?["en"], source?["en"]] {
            if let candidate, !candidate.isEmpty { return candidate }
        }
        return nil
    }

    func isAlwaysEnabled(_ name: String) -> Bool {
        name.isEmpty || name == "General" || catalog?.sections[name]?.alwaysEnabled == true
    }

    func sectionTitle(_ name: String, locale: Locale = .current) -> String? {
        value(translations?.sections[name]?.title, catalog?.sections[name]?.title, language: language(for: locale))
    }

    func sectionHelp(_ name: String, locale: Locale = .current) -> String? {
        value(translations?.sections[name]?.help, catalog?.sections[name]?.help, language: language(for: locale))
    }

    func fieldTitle(_ key: String, in section: String, locale: Locale = .current) -> String? {
        let language = language(for: locale)
        let specified = catalog?.sections[section]?.entries[key]?.title[language]
        if language == "zh-Hans", let specified, specified != key, specified.count < 32,
           specified.unicodeScalars.contains(where: { (0x4E00...0x9FFF).contains($0.value) }) { return specified }
        return value(translations?.fields[key], catalog?.sections[section]?.entries[key]?.title, language: language)
    }

    func fieldHelp(_ key: String, in section: String, locale: Locale = .current) -> String? {
        value(translations?.entryHelp[section + "." + key], catalog?.sections[section]?.entries[key]?.help,
              language: language(for: locale))
    }
}
