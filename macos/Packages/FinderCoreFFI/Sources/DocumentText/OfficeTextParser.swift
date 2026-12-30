import Foundation

/// Pulls the text out of the XML parts of PowerPoint and Excel files.
///
/// PowerPoint: `a:t` text, with a line per paragraph and break. Excel: sheet names, the shared cell
/// text (without phonetic guides), and text that sheets hold themselves (inline text and the text
/// results of formulas). Numbers and dates are not text. As for Word documents, only UTF-8 parts without a
/// document type declaration are parsed. Where a part gives the same content in several forms (for older
/// versions of the app), only the first is read.
enum OfficeTextParser {
    private static let drawing: Set<String> = [
        "http://schemas.openxmlformats.org/drawingml/2006/main", "http://purl.oclc.org/ooxml/drawingml/main",
    ]
    private static let spreadsheet: Set<String> = [
        "http://schemas.openxmlformats.org/spreadsheetml/2006/main", "http://purl.oclc.org/ooxml/spreadsheetml/main",
    ]

    /// The text of all parts of `kind` in `bytes`, in reading order, and whether time ran out. Parts
    /// that are damaged or too large are skipped; what was read before a limit is kept.
    static func text(
        from bytes: [UInt8], kind: DocumentText.Kind, limits: DocumentTextLimits,
        now: @escaping () -> ContinuousClock.Instant = { ContinuousClock().now }
    ) -> (text: String?, timedOut: Bool) {
        guard let archive = try? ZipArchiveReader(bytes: bytes, maxEntries: limits.maxZipEntries) else {
            return (nil, false)
        }
        let meter = WorkMeter(maxBytes: limits.maxTotalXMLBytes, time: limits.officeTimeBudget, now: now)
        var budget = TextBudget(maxBytes: limits.maxTextBytes)
        for part in OfficePackage.parts(in: archive.entries, kind: kind) {
            guard budget.usedBytes < limits.maxTextBytes, meter.hasWorkLeft else { break }
            guard let xml = try? archive.contents(of: part, maxBytes: limits.maxXMLBytes, meter: meter),
                let found = text(fromPart: xml, kind: kind, maxTextBytes: limits.maxTextBytes - budget.usedBytes, meter: meter)
            else { continue }
            budget.append(found.text)
            if found.isCut { break }
        }
        return (budget.text, meter.isTimedOut)
    }

    private static func text(
        fromPart xml: [UInt8], kind: DocumentText.Kind, maxTextBytes: Int, meter: WorkMeter
    ) -> (text: String, isCut: Bool)? {
        guard DOCXTextParser.isUTF8(xml), !DOCXTextParser.declaresDocumentType(xml) else { return nil }
        let collector: Collector = kind == .pptx
            ? SlideCollector(namespaces: drawing, maxTextBytes: maxTextBytes, meter: meter)
            : CellCollector(namespaces: spreadsheet, maxTextBytes: maxTextBytes, meter: meter)
        let parser = XMLParser(data: Data(xml))
        parser.shouldProcessNamespaces = true
        parser.shouldReportNamespacePrefixes = false
        parser.shouldResolveExternalEntities = false
        parser.delegate = collector
        guard parser.parse() || collector.stoppedAtLimit else { return nil }
        return (collector.budget.text, collector.budget.isFull)
    }

    private static let compatibility = "http://schemas.openxmlformats.org/markup-compatibility/2006"

    private class Collector: NSObject, XMLParserDelegate {
        private let namespaces: Set<String>
        private let meter: WorkMeter
        private(set) var budget: TextBudget
        private(set) var stoppedAtLimit = false
        private var elements = 0
        /// For each open `mc:AlternateContent`: whether one of its forms was already taken.
        private var alternates: [Bool] = []
        /// Depth inside a form that isn't read.
        private var skippedDepth = 0

        init(namespaces: Set<String>, maxTextBytes: Int, meter: WorkMeter) {
            self.namespaces = namespaces
            self.meter = meter
            budget = TextBudget(maxBytes: maxTextBytes)
        }

        /// Overridden: whether characters here are text.
        var isInText: Bool { false }
        func started(_ element: String, _ attributes: [String: String]) {}
        func ended(_ element: String) {}

        final func append(_ piece: String) { budget.append(piece) }

        final func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?,
            qualifiedName qName: String?, attributes attributeDict: [String: String] = [:]
        ) {
            elements += 1
            // A clock check per element would cost more than the parsing.
            if elements % 1_024 == 0 && meter.checkTimedOut() { return stop(parser) }
            if skippedDepth > 0 {
                skippedDepth += 1
                return
            }
            if namespaceURI == OfficeTextParser.compatibility {
                if elementName == "AlternateContent" { alternates.append(false) }
                if elementName == "Choice" || elementName == "Fallback", let taken = alternates.last {
                    if taken { skippedDepth = 1 } else { alternates[alternates.count - 1] = true }
                }
                return
            }
            guard let namespaceURI, namespaces.contains(namespaceURI) else { return }
            started(elementName, attributeDict)
            if budget.isFull { stop(parser) }
        }

        final func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName qName: String?
        ) {
            if skippedDepth > 0 {
                skippedDepth -= 1
                return
            }
            if namespaceURI == OfficeTextParser.compatibility {
                if elementName == "AlternateContent" { alternates.removeLast() }
                return
            }
            guard let namespaceURI, namespaces.contains(namespaceURI) else { return }
            ended(elementName)
            if budget.isFull { stop(parser) }
        }

        private func stop(_ parser: XMLParser) {
            stoppedAtLimit = true
            parser.abortParsing()
        }

        final func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard skippedDepth == 0, isInText else { return }
            append(string)
            if budget.isFull { stop(parser) }
        }

        final func parser(_ parser: XMLParser, foundCDATA CDATABlock: Data) {
            self.parser(parser, foundCharacters: String(decoding: CDATABlock, as: UTF8.self))
        }
    }

    private final class SlideCollector: Collector {
        private var textDepth = 0

        override var isInText: Bool { textDepth > 0 }

        override func started(_ element: String, _ attributes: [String: String]) {
            if element == "t" { textDepth += 1 }
            if element == "br" { append("\n") }
        }

        override func ended(_ element: String) {
            if element == "t" { textDepth -= 1 }
            if element == "p" { append("\n") }
        }
    }

    private final class CellCollector: Collector {
        /// Inside `si` (one shared text) or `is` (one inline text).
        private var stringDepth = 0
        private var phoneticDepth = 0
        private var textDepth = 0
        private var cellHoldsText = false
        private var inValue = false

        override var isInText: Bool { (textDepth > 0 && stringDepth > 0 && phoneticDepth == 0) || (inValue && cellHoldsText) }

        override func started(_ element: String, _ attributes: [String: String]) {
            switch element {
            case "sheet":
                if let name = attributes["name"] { append(name + "\n") }
            case "si", "is": stringDepth += 1
            case "rPh": phoneticDepth += 1
            case "t": textDepth += 1
            // A formula's text result. Shared text is a number here, pointing into the shared part.
            case "c": cellHoldsText = attributes["t"] == "str"
            case "v": inValue = true
            default: break
            }
        }

        override func ended(_ element: String) {
            switch element {
            case "si", "is":
                stringDepth -= 1
                append("\n")
            case "rPh": phoneticDepth -= 1
            case "t": textDepth -= 1
            case "v":
                inValue = false
                if cellHoldsText { append("\n") }
            case "c": cellHoldsText = false
            default: break
            }
        }
    }
}
