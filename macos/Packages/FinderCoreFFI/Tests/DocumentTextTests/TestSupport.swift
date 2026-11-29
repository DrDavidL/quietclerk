import AppKit
import Compression
import Foundation
import PDFKit
import XCTest

@testable import DocumentText

/// Builders for synthetic test documents. All text is invented; no real records are used.
enum TestDocuments {
    static func size(of url: URL) -> Int {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
    }

    static func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("DocumentTextTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// A PDF with one line of real (selectable) text per page.
    static func makePDF(pages: [String], at url: URL) {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let context = CGContext(url as CFURL, mediaBox: &box, nil) else { return }
        for text in pages {
            context.beginPDFPage(nil)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            (text as NSString).draw(
                at: CGPoint(x: 72, y: 700),
                withAttributes: [.font: NSFont.systemFont(ofSize: 14)]
            )
            NSGraphicsContext.restoreGraphicsState()
            context.endPDFPage()
        }
        context.closePDF()
    }

    /// A DOCX written by AppKit's own Office Open XML writer.
    static func makeAppleDOCX(text: String, at url: URL) throws {
        let attributed = NSAttributedString(string: text)
        let data = try attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.officeOpenXML]
        )
        try data.write(to: url)
    }

    /// A Word-style package assembled from hand-written XML and compressed by `/usr/bin/zip`, so
    /// the archive does not come from Apple's writer.
    static func makeZipToolDOCX(documentXML: String, at url: URL) throws {
        let staging = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: staging) }
        let word = staging.appendingPathComponent("word", isDirectory: true)
        try FileManager.default.createDirectory(at: word, withIntermediateDirectories: true)
        try contentTypesXML.write(
            to: staging.appendingPathComponent("[Content_Types].xml"), atomically: true, encoding: .utf8)
        try documentXML.write(
            to: word.appendingPathComponent("document.xml"), atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/zip")
        process.currentDirectoryURL = staging
        process.arguments = ["-X", "-q", "-r", url.path, "[Content_Types].xml", "word"]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, "zip failed")
    }

    static let contentTypesXML = """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">\
        <Default Extension="xml" ContentType="application/xml"/>\
        <Override PartName="/word/document.xml" \
        ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>\
        </Types>
        """

    static func wordDocument(body: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8" standalone="yes"?>
        <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>\(body)</w:body></w:document>
        """
    }
}

/// Builds ZIP archives byte by byte so tests can forge sizes, flags and offsets.
struct ZipBuilder {
    struct Item {
        var name: String
        var content: [UInt8]
        var method: UInt16 = 8
        var flags: UInt16 = 0
        /// Size written into the headers instead of the real one.
        var declaredUncompressedSize: UInt32?
    }

    var items: [Item]
    var zip64Locator = false
    var totalEntriesOverride: UInt16?
    var centralOffsetOverride: UInt32?

    func build() -> [UInt8] {
        var out: [UInt8] = []
        var central: [UInt8] = []
        for item in items {
            let payload = item.method == 8 ? Self.deflate(item.content) : item.content
            let declared = item.declaredUncompressedSize ?? UInt32(item.content.count)
            let nameBytes = Array(item.name.utf8)
            let localOffset = UInt32(out.count)

            out += Self.le32(0x0403_4B50) + Self.le16(20) + Self.le16(item.flags) + Self.le16(item.method)
            out += Self.le16(0) + Self.le16(0) + Self.le32(0)
            out += Self.le32(UInt32(payload.count)) + Self.le32(declared)
            out += Self.le16(UInt16(nameBytes.count)) + Self.le16(0) + nameBytes + payload

            central += Self.le32(0x0201_4B50) + Self.le16(20) + Self.le16(20) + Self.le16(item.flags)
            central += Self.le16(item.method) + Self.le16(0) + Self.le16(0) + Self.le32(0)
            central += Self.le32(UInt32(payload.count)) + Self.le32(declared)
            central += Self.le16(UInt16(nameBytes.count)) + Self.le16(0) + Self.le16(0)
            central += Self.le16(0) + Self.le16(0) + Self.le32(0) + Self.le32(localOffset) + nameBytes
        }
        let centralOffset = UInt32(out.count)
        out += central
        if zip64Locator {
            out += Self.le32(0x0706_4B50) + [UInt8](repeating: 0, count: 16)
        }
        let count = totalEntriesOverride ?? UInt16(items.count)
        out += Self.le32(0x0605_4B50) + Self.le16(0) + Self.le16(0) + Self.le16(count) + Self.le16(count)
        out += Self.le32(UInt32(central.count)) + Self.le32(centralOffsetOverride ?? centralOffset)
        out += Self.le16(0)
        return out
    }

    static func deflate(_ input: [UInt8]) -> [UInt8] {
        let capacity = input.count + 1024
        var output = [UInt8](repeating: 0, count: capacity)
        let size = compression_encode_buffer(
            &output, capacity, input, input.count, nil, COMPRESSION_ZLIB)
        return Array(output.prefix(size))
    }

    static func le16(_ value: UInt16) -> [UInt8] { [UInt8(value & 0xFF), UInt8(value >> 8)] }
    static func le32(_ value: UInt32) -> [UInt8] {
        [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8(value >> 24)]
    }
}

extension DocumentText.ParseResult {
    var text: String? {
        if case .text(let value) = self { return value }
        return nil
    }
}

/// What the app does for one document: bounded read, then parse.
func extract(_ url: URL, limits: DocumentTextLimits = DocumentTextLimits()) -> DocumentText.ParseResult {
    guard let kind = DocumentText.kind(forPathExtension: url.pathExtension),
        case .bytes(let bytes) = FileReader.read(url, maxBytes: limits.maxFileBytes)
    else { return .noText }
    return DocumentText.parse(bytes: bytes, kind: kind, limits: limits)
}
