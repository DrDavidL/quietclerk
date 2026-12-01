import Foundation

/// Pulls the visible body text out of a WordprocessingML `word/document.xml` part.
///
/// Text comes from `w:t` runs; `w:tab`, `w:br` and `w:cr` inside a run become a tab or a newline,
/// and every paragraph ends with a newline. Deleted text (`w:delText`), field codes and properties
/// are ignored. A part that declares a DTD is refused, which rules out entity-expansion attacks.
enum DOCXTextParser {
    static let namespaces: Set<String> = [
        "http://schemas.openxmlformats.org/wordprocessingml/2006/main",
        "http://purl.oclc.org/ooxml/wordprocessingml/main",
    ]

    static func text(fromDocumentXML xml: [UInt8], maxTextBytes: Int) -> String? {
        guard isUTF8(xml), !declaresDocumentType(xml) else { return nil }
        let delegate = Collector(maxTextBytes: maxTextBytes)
        let parser = XMLParser(data: Data(xml))
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = delegate
        let completed = parser.parse()
        guard completed || delegate.stoppedAtLimit else { return nil }
        return delegate.text
    }

    /// True only for UTF-8 input: no UTF-16/UTF-32 byte-order mark or NUL-padded start, and an XML
    /// declaration that names no encoding or names UTF-8. Anything else is refused rather than
    /// handed to a parser whose prolog checks assume single-byte ASCII markup.
    static func isUTF8(_ xml: [UInt8]) -> Bool {
        if xml.starts(with: [0xFE, 0xFF]) || xml.starts(with: [0xFF, 0xFE]) { return false }
        if xml.prefix(4).contains(0) { return false }
        var body = xml[...]
        if body.starts(with: [0xEF, 0xBB, 0xBF]) { body = body.dropFirst(3) }
        // XML must begin with markup. Anything else (for example EBCDIC, which libxml2 also
        // detects) is refused, because the prolog scan below reads ASCII.
        let whitespace: Set<UInt8> = [0x20, 0x09, 0x0A, 0x0D]
        guard body.drop(while: { whitespace.contains($0) }).first == UInt8(ascii: "<") else { return false }
        // An XML declaration is "<?xml" followed by whitespace; "<?xml-stylesheet" is not one.
        let declarationStart = Array("<?xml".utf8)
        guard body.starts(with: declarationStart),
            let after = body.dropFirst(declarationStart.count).first, whitespace.contains(after)
        else { return true }
        guard let end = position(of: Array("?>".utf8), in: body, from: body.startIndex) else { return false }
        let declaration = String(decoding: body[..<end], as: UTF8.self).lowercased()
        // XML whitespace (as Characters: "\r\n" is a single Character in Swift).
        let space: Set<Character> = [" ", "\t", "\r", "\n", "\r\n"]
        // `encoding` as an attribute name: preceded by whitespace, then optional whitespace and "=".
        var searchFrom = declaration.startIndex
        var valueStart: Substring?
        while let range = declaration.range(of: "encoding", range: searchFrom..<declaration.endIndex) {
            searchFrom = range.upperBound
            guard range.lowerBound > declaration.startIndex,
                space.contains(declaration[declaration.index(before: range.lowerBound)])
            else { continue }
            let afterName = declaration[range.upperBound...].drop { space.contains($0) }
            guard afterName.first == "=" else { continue }
            valueStart = afterName.dropFirst().drop { space.contains($0) }
            break
        }
        guard let rest = valueStart else { return true }
        guard let quote = rest.first, quote == "\"" || quote == "'" else { return false }
        let value = rest.dropFirst().prefix { $0 != quote }
        return value == "utf-8" || value == "utf8"
    }

    /// True when a `<!DOCTYPE` (or any other `<!` declaration) appears anywhere before the root
    /// element. Comments and processing instructions in the prolog are skipped, however long.
    static func declaresDocumentType(_ xml: [UInt8]) -> Bool {
        let lt = UInt8(ascii: "<")
        var index = 0
        while index < xml.count {
            guard xml[index] == lt, index + 1 < xml.count else {
                index += 1
                continue
            }
            let next = xml[index + 1]
            if next == UInt8(ascii: "?") {
                index = position(of: Array("?>".utf8), in: xml[...], from: index + 2) ?? xml.count
            } else if next == UInt8(ascii: "!") {
                if matches(Array("<!--".utf8), in: xml[...], at: index) {
                    index = position(of: Array("-->".utf8), in: xml[...], from: index + 4) ?? xml.count
                } else {
                    return true
                }
            } else {
                return false  // root element reached
            }
        }
        return false
    }

    // Slices keep their parent's indices, so callers can scan without copying the buffer.
    private static func matches(_ pattern: [UInt8], in bytes: ArraySlice<UInt8>, at offset: Int) -> Bool {
        guard offset >= bytes.startIndex, offset + pattern.count <= bytes.endIndex else { return false }
        for (i, byte) in pattern.enumerated() where bytes[offset + i] != byte { return false }
        return true
    }

    /// Index just past the first match of `pattern` at or after `start`.
    private static func position(of pattern: [UInt8], in bytes: ArraySlice<UInt8>, from start: Int) -> Int? {
        var index = start
        while index + pattern.count <= bytes.endIndex {
            if matches(pattern, in: bytes, at: index) { return index + pattern.count }
            index += 1
        }
        return nil
    }

    private final class Collector: NSObject, XMLParserDelegate {
        private let maxTextBytes: Int
        private(set) var text = ""
        private(set) var stoppedAtLimit = false
        private var usedBytes = 0
        private var runDepth = 0
        private var textDepth = 0

        init(maxTextBytes: Int) {
            self.maxTextBytes = maxTextBytes
        }

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
            qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
        ) {
            guard let namespaceURI, DOCXTextParser.namespaces.contains(namespaceURI) else { return }
            switch elementName {
            case "r": runDepth += 1
            case "t": textDepth += 1
            case "tab" where runDepth > 0: append("\t", parser)
            case "br" where runDepth > 0, "cr" where runDepth > 0: append("\n", parser)
            default: break
            }
        }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard let namespaceURI, DOCXTextParser.namespaces.contains(namespaceURI) else { return }
            switch elementName {
            case "r": runDepth = max(0, runDepth - 1)
            case "t": textDepth = max(0, textDepth - 1)
            case "p": append("\n", parser)
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            if textDepth > 0 { append(string, parser) }
        }

        func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            if textDepth > 0 { append(String(decoding: CDATABlock, as: UTF8.self), parser) }
        }

        private func append(_ piece: String, _ parser: XMLParser) {
            guard !stoppedAtLimit else { return }
            let size = piece.utf8.count
            if usedBytes + size <= maxTextBytes {
                text += piece
                usedBytes += size
                return
            }
            for character in piece {
                let characterSize = character.utf8.count
                if usedBytes + characterSize > maxTextBytes { break }
                text.append(character)
                usedBytes += characterSize
            }
            stoppedAtLimit = true
            parser.abortParsing()
        }
    }
}
