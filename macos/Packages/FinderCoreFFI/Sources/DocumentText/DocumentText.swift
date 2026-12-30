import Darwin
import Foundation
import PDFKit

/// Bounds for extracting text from one document.
public struct DocumentTextLimits: Sendable, Equatable {
    /// Largest file that is read at all, enforced while reading.
    public var maxFileBytes: Int
    /// Largest extracted text, in UTF-8 bytes. Longer text is cut on a character boundary.
    public var maxTextBytes: Int
    /// PDF pages read at most.
    public var maxPDFPages: Int
    /// Time allowed for one PDF, checked between pages.
    public var pdfTimeBudget: Duration
    /// Largest XML part after decompression (actual bytes, not the size the archive declares).
    public var maxXMLBytes: Int
    /// Archives with more entries than this are refused.
    public var maxZipEntries: Int
    /// PowerPoint and Excel: XML decompressed in total, over all parts.
    public var maxTotalXMLBytes: Int
    /// PowerPoint and Excel: time allowed for one file.
    public var officeTimeBudget: Duration
    /// PowerPoint and Excel: largest ZIP directory read.
    public var maxZipDirectoryBytes: Int

    public init(
        maxFileBytes: Int = 64 << 20,
        maxTextBytes: Int = 1 << 20,
        maxPDFPages: Int = 2_000,
        pdfTimeBudget: Duration = .seconds(10),
        maxXMLBytes: Int = 32 << 20,
        maxZipEntries: Int = 10_000,
        maxTotalXMLBytes: Int = 64 << 20,
        officeTimeBudget: Duration = .seconds(10),
        maxZipDirectoryBytes: Int = 8 << 20
    ) {
        self.maxFileBytes = maxFileBytes
        self.maxTextBytes = maxTextBytes
        self.maxPDFPages = maxPDFPages
        self.pdfTimeBudget = pdfTimeBudget
        self.maxXMLBytes = maxXMLBytes
        self.maxZipEntries = maxZipEntries
        self.maxTotalXMLBytes = maxTotalXMLBytes
        self.officeTimeBudget = officeTimeBudget
        self.maxZipDirectoryBytes = maxZipDirectoryBytes
    }
}

/// Parses text out of PDF, Word, PowerPoint and Excel bytes. Pure: it never touches the file system, so it can run in
/// the sandboxed extraction helper that has no file access.
public enum DocumentText {
    public enum ParseResult: Equatable, Sendable {
        case text(String)
        /// Unsupported, malformed, locked, or no text. The same bytes give the same answer.
        case noText
        /// The time budget ran out before any usable text was found. A later attempt may do
        /// better, so callers retry (a bounded number of times) instead of settling for no text.
        case timedOut
    }

    public enum Kind: String, Sendable {
        case pdf
        case docx
        /// PowerPoint: also slide shows and decks with macros.
        case pptx
        /// Excel: also workbooks with macros.
        case xlsx

        /// Read through `OfficePackage`, which copies only the text parts.
        public var isPartlyRead: Bool { self == .pptx || self == .xlsx }
    }

    private static let kinds: [String: Kind] = [
        "pdf": .pdf, "docx": .docx, "pptx": .pptx, "ppsx": .pptx, "pptm": .pptx, "xlsx": .xlsx, "xlsm": .xlsx,
    ]

    public static var supportedExtensions: Set<String> { Set(kinds.keys) }

    public static func kind(forPathExtension pathExtension: String) -> Kind? {
        kinds[pathExtension.lowercased()]
    }

    /// The version token the index keeps for a file: the file's own (`FileStamp.token`), except for
    /// PowerPoint and Excel. Theirs is changed in a fixed way, so an entry written before their text
    /// was read no longer matches and the file is read once more; from then on it matches.
    public static func indexToken(_ fileToken: UInt64, forPathExtension pathExtension: String) -> UInt64 {
        guard kind(forPathExtension: pathExtension)?.isPartlyRead == true else { return fileToken }
        return FileVersion.reservingSpecialValues(fileToken ^ 0x4F46_4649_4345_0001)
    }

    public static func parse(
        bytes: [UInt8], kind: Kind, limits: DocumentTextLimits = DocumentTextLimits()
    ) -> ParseResult {
        guard bytes.count <= limits.maxFileBytes else { return .noText }
        switch kind {
        case .pdf:
            let pdf = pdfText(from: bytes, limits: limits)
            return result(for: pdf.text, timedOut: pdf.timedOut)
        case .docx:
            return result(for: docxText(from: bytes, limits: limits), timedOut: false)
        case .pptx, .xlsx:
            let office = OfficeTextParser.text(from: bytes, kind: kind, limits: limits)
            return result(for: office.text, timedOut: office.timedOut)
        }
    }

    /// Cleans extracted text; text that is empty after cleaning counts as none, and none found
    /// before a deadline is `.timedOut` rather than `.noText`.
    static func result(for text: String?, timedOut: Bool) -> ParseResult {
        let cleaned = text?.replacingOccurrences(of: "\u{0}", with: " ")
        if let cleaned, !cleaned.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .text(cleaned)
        }
        return timedOut ? .timedOut : .noText
    }

    /// The text of the first pages within the limits, and whether the time budget cut it short.
    static func pdfText(
        from bytes: [UInt8], limits: DocumentTextLimits,
        now: () -> ContinuousClock.Instant = { ContinuousClock().now }
    ) -> (text: String?, timedOut: Bool) {
        guard let document = PDFDocument(data: Data(bytes)), !document.isLocked else { return (nil, false) }
        let deadline = now().advanced(by: limits.pdfTimeBudget)
        var budget = TextBudget(maxBytes: limits.maxTextBytes)
        let pageCount = min(document.pageCount, limits.maxPDFPages)
        var timedOut = false
        for index in 0..<pageCount {
            if budget.isFull { break }
            if now() >= deadline {
                timedOut = true
                break
            }
            autoreleasepool {
                if let pageText = document.page(at: index)?.string {
                    if index > 0 { budget.append("\n") }
                    budget.append(pageText)
                }
            }
        }
        // The last page read may itself have run past the deadline.
        if !timedOut && !budget.isFull && now() >= deadline { timedOut = true }
        return (budget.text, timedOut)
    }

    static func docxText(from bytes: [UInt8], limits: DocumentTextLimits) -> String? {
        do {
            let archive = try ZipArchiveReader(bytes: bytes, maxEntries: limits.maxZipEntries)
            let xml = try archive.contents(of: "word/document.xml", maxBytes: limits.maxXMLBytes)
            return DOCXTextParser.text(fromDocumentXML: xml, maxTextBytes: limits.maxTextBytes)
        } catch {
            return nil
        }
    }
}

/// Accumulates text up to a UTF-8 byte limit, cutting on a character boundary.
struct TextBudget {
    let maxBytes: Int
    private(set) var text = ""
    private(set) var usedBytes = 0
    private(set) var isFull = false

    init(maxBytes: Int) {
        self.maxBytes = maxBytes
    }

    mutating func append(_ piece: String) {
        guard !isFull else { return }
        let size = piece.utf8.count
        if usedBytes + size <= maxBytes {
            text += piece
            usedBytes += size
            return
        }
        for character in piece {
            let characterSize = character.utf8.count
            if usedBytes + characterSize > maxBytes { break }
            text.append(character)
            usedBytes += characterSize
        }
        isFull = true
    }
}
