import Foundation
#if canImport(FoundationXML)
import FoundationXML
#endif

/// iOS has XMLParser, but no XMLDocument. Keep the Mac metadata logic while
/// patching only edited leaf ranges in the original UTF-8 XML. Comments,
/// attributes, unknown elements and whitespace remain byte-for-byte intact.
final class MusicXMLElement {
    let name: String?
    var children: [MusicXMLElement] = []
    var originalValue = ""
    var replacement: String?
    var contentRange: Range<Int>?
    var fullRange: Range<Int>?
    var openingEnd = 0
    var selfClosing = false
    var stringValue: String? {
        get { replacement ?? originalValue }
        set { replacement = newValue ?? "" }
    }
    init(_ name: String) { self.name = name }
    func elements(forName name: String) -> [MusicXMLElement] { children.filter { $0.name == name } }
}

final class MusicXMLDocument: NSObject, XMLParserDelegate {
    struct Options: OptionSet {
        let rawValue: Int
        static let nodePreserveAll = Options(rawValue: 1)
        static let nodeLoadExternalEntitiesNever = Options(rawValue: 2)
    }
    private var bytes: [UInt8] = []
    private var root: MusicXMLElement?
    private var stack: [MusicXMLElement] = []
    private var elements: [MusicXMLElement] = []

    init(data: Data, options: Options = []) throws {
        super.init()
        guard data.count <= 8 * 1024 * 1024,
              var text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .utf16) else {
            throw MusicLibraryError.message("曲目资料过大或编码无效。")
        }
        // A format-preserving UTF-8 export must not retain a UTF-16 declaration.
        text = text.replacingOccurrences(of: #"encoding\s*=\s*(["'])utf-16\1"#,
                                         with: "encoding=\"utf-8\"", options: [.regularExpression, .caseInsensitive])
        guard text.range(of: "<!DOCTYPE", options: .caseInsensitive) == nil,
              text.range(of: "<!ENTITY", options: .caseInsensitive) == nil else {
            throw MusicLibraryError.message("曲目资料不支持外部实体或 DTD。")
        }
        bytes = Array(text.utf8)
        let parser = XMLParser(data: Data(bytes))
        parser.shouldResolveExternalEntities = false
        parser.externalEntityResolvingPolicy = .never
        parser.delegate = self
        guard parser.parse(), root != nil, stack.isEmpty else {
            throw MusicLibraryError.message(MusicText.format("Music.xml 无法解析（第 %lld 行）。", parser.lineNumber))
        }
        try indexRanges()
    }

    func rootElement() -> MusicXMLElement? { root }
    func xmlData(options: Options = []) -> Data {
        var patches: [(Range<Int>, [UInt8])] = []
        for node in elements {
            guard let replacement = node.replacement, replacement != node.originalValue else { continue }
            let escaped = replacement.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\r", with: "&#13;")
            if node.selfClosing, let range = node.fullRange {
                var opening = Array(bytes[range])
                opening.removeLast(2)
                opening.append(62)
                let value = opening + Array(escaped.utf8) + Array("</\(node.name ?? "")>".utf8)
                patches.append((range, value))
            } else if let range = node.contentRange {
                patches.append((range, Array(escaped.utf8)))
            }
        }
        var output = bytes
        for (range, replacement) in patches.sorted(by: { $0.0.lowerBound > $1.0.lowerBound }) {
            output.replaceSubrange(range, with: replacement)
        }
        return Data(output)
    }

    func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
                qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]) {
        guard stack.count < 64, elements.count < 100_000 else { parser.abortParsing(); return }
        let node = MusicXMLElement(elementName)
        if let parent = stack.last { parent.children.append(node) } else { root = node }
        elements.append(node); stack.append(node)
    }
    func parser(_ parser: XMLParser, foundCharacters string: String) { stack.last?.originalValue += string }
    func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
        stack.last?.originalValue += String(decoding: CDATABlock, as: UTF8.self)
    }
    func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?) {
        _ = stack.popLast()
    }

    private func indexRanges() throws {
        var cursor = 0, nextElement = 0
        var open: [(MusicXMLElement, Int)] = []
        func matches(_ ascii: String, at index: Int) -> Bool {
            let token = Array(ascii.utf8)
            return index + token.count <= bytes.count && bytes[index..<(index + token.count)].elementsEqual(token)
        }
        func skip(until token: String, from index: Int) -> Int? {
            var i = index
            while i < bytes.count { if matches(token, at: i) { return i + token.utf8.count }; i += 1 }
            return nil
        }
        while cursor < bytes.count {
            guard bytes[cursor] == 60 else { cursor += 1; continue }
            if matches("<!--", at: cursor), let end = skip(until: "-->", from: cursor + 4) { cursor = end; continue }
            if matches("<![CDATA[", at: cursor), let end = skip(until: "]]>", from: cursor + 9) { cursor = end; continue }
            if matches("<?", at: cursor), let end = skip(until: "?>", from: cursor + 2) { cursor = end; continue }
            var end = cursor + 1
            var quote: UInt8?
            while end < bytes.count {
                let byte = bytes[end]
                if let current = quote { if byte == current { quote = nil } }
                else if byte == 34 || byte == 39 { quote = byte }
                else if byte == 62 { break }
                end += 1
            }
            guard end < bytes.count else { throw MusicLibraryError.message("曲目资料编码无效。") }
            if bytes[cursor + 1] == 47 {
                guard let (node, start) = open.popLast() else { throw MusicLibraryError.message("曲目资料编码无效。") }
                node.contentRange = node.openingEnd..<cursor
                node.fullRange = start..<(end + 1)
            } else {
                guard nextElement < elements.count else { throw MusicLibraryError.message("曲目资料编码无效。") }
                let node = elements[nextElement]; nextElement += 1
                node.openingEnd = end + 1
                node.selfClosing = bytes[end - 1] == 47
                if node.selfClosing { node.fullRange = cursor..<(end + 1) }
                else { open.append((node, cursor)) }
            }
            cursor = end + 1
        }
        guard nextElement == elements.count, open.isEmpty else { throw MusicLibraryError.message("曲目资料编码无效。") }
    }
}
