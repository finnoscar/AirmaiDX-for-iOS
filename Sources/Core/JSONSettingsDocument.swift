import Foundation
import CoreFoundation

/// JSON stays typed: editing a string never silently turns it into a number,
/// and booleans, null, arrays and unknown nested fields survive a save.
public struct JSONSettingsDocument: Sendable {
    public enum Component: Hashable, Sendable { case key(String), index(Int) }
    public enum ValueKind: String, Sendable { case string, number, boolean, null }
    public struct Field: Identifiable, Sendable {
        public let path: [Component]
        public let key: String
        public let group: String
        public let kind: ValueKind
        public let value: String
        public var id: String {
            path.map { component in
                switch component {
                case .key(let key): "/" + key.replacingOccurrences(of: "~", with: "~0").replacingOccurrences(of: "/", with: "~1")
                case .index(let index): "/\(index)"
                }
            }.joined()
        }
    }
    private indirect enum Value: Sendable {
        case object([String: Value]), array([Value]), scalar(ValueKind, String)
        init(_ object: Any) throws {
            switch object {
            case let value as String: self = .scalar(.string, value)
            case let value as NSNumber:
                let boolean = CFGetTypeID(value) == CFBooleanGetTypeID()
                self = .scalar(boolean ? .boolean : .number, boolean ? (value.boolValue ? "true" : "false") : value.stringValue)
            case is NSNull: self = .scalar(.null, "null")
            case let value as [String: Any]: self = .object(try value.mapValues(Value.init))
            case let value as [Any]: self = .array(try value.map(Value.init))
            default: throw ConfigurationEditingError.invalidJSON
            }
        }
        var serialized: String {
            switch self {
            case .scalar(.string, let text):
                let data = try! JSONSerialization.data(withJSONObject: text, options: [.fragmentsAllowed, .withoutEscapingSlashes])
                return String(decoding: data, as: UTF8.self)
            case .scalar(_, let text): return text
            case .array(let values): return "[" + values.map(\.serialized).joined(separator: ", ") + "]"
            case .object(let values):
                return "{\n" + values.keys.sorted().map { key in
                    "  " + Value.scalar(.string, key).serialized + ": " + values[key]!.serialized.replacingOccurrences(of: "\n", with: "\n  ")
                }.joined(separator: ",\n") + "\n}"
            }
        }
        mutating func set(_ path: ArraySlice<Component>, kind: ValueKind, value: String) throws {
            guard let first = path.first else {
                guard case .scalar(let current, _) = self, kind == current else { throw ConfigurationEditingError.invalidJSON }
                self = .scalar(kind, value); return
            }
            switch (self, first) {
            case (.object(var object), .key(let key)):
                guard var child = object[key] else { throw ConfigurationEditingError.invalidJSON }
                try child.set(path.dropFirst(), kind: kind, value: value); object[key] = child; self = .object(object)
            case (.array(var array), .index(let index)):
                guard array.indices.contains(index) else { throw ConfigurationEditingError.invalidJSON }
                try array[index].set(path.dropFirst(), kind: kind, value: value); self = .array(array)
            default: throw ConfigurationEditingError.invalidJSON
            }
        }
    }
    private var root: Value
    public init(text: String) throws {
        guard text.utf8.count <= 8 * 1024 * 1024 else { throw ConfigurationEditingError.invalidJSON }
        let object = try JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])
        root = try Value(object)
    }
    public var text: String { root.serialized + "\n" }
    public var fields: [Field] {
        var result: [Field] = []
        func walk(_ value: Value, path: [Component], labels: [String]) {
            switch value {
            case .object(let object):
                for key in object.keys.sorted() { walk(object[key]!, path: path + [.key(key)], labels: labels + [key]) }
            case .array(let array):
                for (index, value) in array.enumerated() { walk(value, path: path + [.index(index)], labels: labels + ["[\(index)]"]) }
            case .scalar(let kind, let text):
                result.append(Field(path: path, key: labels.last ?? "$", group: labels.dropLast().joined(separator: "."), kind: kind, value: text))
            }
        }
        walk(root, path: [], labels: [])
        return result
    }
    public mutating func set(_ field: Field, value: String) throws {
        if field.kind == .number {
            let valid = value.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
            guard valid, let number = Double(value), number.isFinite else { throw ConfigurationEditingError.invalidNumber }
        }
        if field.kind == .boolean, !["true", "false"].contains(value) { throw ConfigurationEditingError.invalidJSON }
        if field.kind == .null, value != "null" { throw ConfigurationEditingError.invalidJSON }
        try root.set(field.path[...], kind: field.kind, value: value)
    }
}

public enum ConfigurationEditingError: LocalizedError {
    case invalidJSON, invalidNumber
    public var errorDescription: String? {
        switch self {
        case .invalidJSON: String(localized: "JSON 格式无效，请在原文中修正。")
        case .invalidNumber: String(localized: "请输入有效数字。")
        }
    }
}
