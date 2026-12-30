import XCTest
@testable import DocumentText

final class OfficeTextTests: XCTestCase {
    private let drawing = "http://schemas.openxmlformats.org/drawingml/2006/main"
    private let sheetNS = "http://schemas.openxmlformats.org/spreadsheetml/2006/main"

    private func slide(_ paragraphs: String..., namespace: String? = nil) -> [UInt8] {
        let body = paragraphs.map { "<a:p>\($0)</a:p>" }.joined()
        return Array("""
            <?xml version="1.0" encoding="UTF-8"?><p:sld xmlns:p="urn:p" xmlns:a="\(namespace ?? drawing)">\
            <p:txBody>\(body)</p:txBody></p:sld>
            """.utf8)
    }
    private func run(_ text: String) -> String { "<a:r><a:rPr/><a:t>\(text)</a:t></a:r>" }
    private func sheetXML(_ root: String, _ body: String) -> [UInt8] {
        Array("<?xml version=\"1.0\"?><\(root) xmlns=\"\(sheetNS)\">\(body)</\(root)>".utf8)
    }
    private func item(_ name: String, _ content: [UInt8], method: UInt16 = 8) -> ZipBuilder.Item {
        ZipBuilder.Item(name: name, content: content, method: method)
    }

    /// What the app and helper do together: pick the parts, then parse the small package.
    private func text(
        _ items: [ZipBuilder.Item], _ kind: DocumentText.Kind, limits: DocumentTextLimits = DocumentTextLimits()
    ) throws -> String? {
        guard let parts = try pick(ZipBuilder(items: items).build(), kind, limits: limits) else { return nil }
        return DocumentText.parse(bytes: parts, kind: kind, limits: limits).text
    }
    private func pick(
        _ bytes: [UInt8], _ kind: DocumentText.Kind, limits: DocumentTextLimits = DocumentTextLimits()
    ) throws -> [UInt8]? {
        try OfficePackage.textParts(size: bytes.count, kind: kind, limits: limits) { Array(bytes[$0]) }
    }

    // MARK: PowerPoint

    func testReadsSlidesSmartArtAndNotesInOrder() throws {
        let found = try text([
            item("ppt/notesSlides/notesSlide1.xml", slide(run("Thank Courtney"))),
            item("ppt/slides/slide10.xml", slide(run("Tenth"))),
            item("ppt/slides/slide2.xml", slide(run("Second"), run("Two ") + run("runs") + "<a:br/>" + run("&amp; break"))),
            item("ppt/diagrams/data1.xml", slide(run("Org chart"))),
            item("ppt/slides/slide1.xml", slide(run("First")), method: 0),
            item("ppt/slideMasters/slideMaster1.xml", slide(run("Click to edit"))),
            item("ppt/slideLayouts/slideLayout1.xml", slide(run("Layout"))),
            item("ppt/slides/_rels/slide1.xml.rels", slide(run("Relationship"))),
            item("ppt/diagrams/drawing1.xml", slide(run("Duplicate"))),
            item("ppt/media/image1.png", [1, 2, 3], method: 0),
        ], .pptx)
        XCTAssertEqual(found, "First\nSecond\nTwo runs\n& break\nTenth\nOrg chart\nThank Courtney\n")
    }

    func testReadsStrictNamespaceAndIgnoresOthers() throws {
        XCTAssertEqual(
            try text([item("ppt/slides/slide1.xml", slide(run("Strict"), namespace: "http://purl.oclc.org/ooxml/drawingml/main"))], .pptx),
            "Strict\n")
        XCTAssertNil(try text([item("ppt/slides/slide1.xml", slide(run("Other"), namespace: "urn:other"))], .pptx))
    }

    // MARK: Excel

    func testReadsEveryKindOfCellTextButNotNumbers() throws {
        let found = try text([
            item("xl/worksheets/sheet1.xml", sheetXML("worksheet", """
                <sheetData><row><c t="s"><v>0</v></c><c><v>98765</v></c><c t="str"><f>A1&amp;"x"</f><v>Formula text</v></c>\
                <c t="inlineStr"><is><t>Inline</t></is></c><c t="b"><v>1</v></c></row></sheetData>
                """)),
            item("xl/sharedStrings.xml", sheetXML("sst", """
                <si><t>Courtney Reamer</t></si><si><r><t>Rich </t></r><r><t>text</t></r></si>\
                <si><t>東京</t><rPh sb="0" eb="2"><t>トウキョウ</t></rPh></si>
                """)),
            item("xl/workbook.xml", sheetXML("workbook", "<sheets><sheet name=\"Budget &amp; staff\" sheetId=\"1\"/></sheets>")),
            item("xl/styles.xml", sheetXML("styleSheet", "<t>Style</t>")),
        ], .xlsx)
        XCTAssertEqual(found, "Budget & staff\nCourtney Reamer\nRich text\n東京\nFormula text\nInline\n")
    }

    func testReadsWorkbookWithoutSharedText() throws {
        XCTAssertEqual(
            try text([item("xl/worksheets/sheet1.xml", sheetXML("worksheet", "<c t=\"inlineStr\"><is><t>Only inline</t></is></c>"))], .xlsx),
            "Only inline\n")
        XCTAssertEqual(
            try text([item("xl/SharedStrings.xml", sheetXML("sst", "<si><t>Odd spelling</t></si>"))], .xlsx), "Odd spelling\n")
    }

    // MARK: Large and hostile files

    func testReadsLittleOfAFileFullOfPictures() throws {
        let file = try TestDocuments.temporaryDirectory().appendingPathComponent("deck.pptx")
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let picture = [UInt8](repeating: 7, count: 80 << 20)
        try Data(ZipBuilder(items: [
            item("ppt/media/image1.png", picture, method: 0), item("ppt/slides/slide1.xml", slide(run("Behind pictures"))),
        ]).build()).write(to: file)
        var read = 0
        let (result, stamp) = FileReader.readStamped(file) { size, readRange in
            XCTAssertGreaterThan(size, DocumentTextLimits().maxFileBytes)
            return try OfficePackage.textParts(size: size, kind: .pptx) { range in
                read += range.count
                return try readRange(range)
            }
        }
        guard case .bytes(let bytes) = result else { return XCTFail("\(result)") }
        XCTAssertEqual(DocumentText.parse(bytes: bytes, kind: .pptx).text, "Behind pictures\n")
        XCTAssertLessThan(read, 100_000)
        XCTAssertEqual(stamp, FileStamp.of(path: file.path))
    }

    func testChangedFileGetsNoStampAndMissingFileIsFinal() throws {
        let folder = try TestDocuments.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("deck.pptx")
        try Data(ZipBuilder(items: [item("ppt/slides/slide1.xml", slide(run("Old")))]).build()).write(to: file)
        let (_, stamp) = FileReader.readStamped(file) { size, read in
            let parts = try OfficePackage.textParts(size: size, kind: .pptx, read: read)
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data([0]))
            try handle.close()
            return parts
        }
        XCTAssertNil(stamp, "an edit during the read must not count for either version")
        // The file shrank after its size was taken: try again later rather than call it broken.
        let (shrunk, _) = FileReader.readStamped(file) { size, read in
            XCTAssertEqual(truncate(file.path, 10), 0)
            return try read(0..<size)
        }
        XCTAssertEqual(shrunk, .transientFailure)
        let (outside, _) = FileReader.readStamped(file) { size, read in try read(0..<(size + 1)) }
        XCTAssertEqual(outside, .permanentFailure)
        XCTAssertEqual(FileReader.readStamped(folder.appendingPathComponent("none.pptx")) { _, _ in [] }.0, .permanentFailure)
    }

    func testNotAUsablePackage() throws {
        // A password-protected Office file is an OLE container, not a ZIP.
        let ole: [UInt8] = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1] + [UInt8](repeating: 0, count: 4_096)
        XCTAssertNil(try pick(ole, .pptx))
        XCTAssertNil(try pick([], .pptx))
        XCTAssertNil(try pick(ZipBuilder(items: [item("word/document.xml", slide(run("Word")))]).build(), .pptx))
        let slides = [item("ppt/slides/slide1.xml", slide(run("Text")))]
        XCTAssertNil(try pick(ZipBuilder(items: slides, zip64Locator: true).build(), .pptx))
        XCTAssertNil(try pick(ZipBuilder(items: slides, centralOffsetOverride: 0xFFFF_FF00).build(), .pptx))
        XCTAssertNil(try pick(ZipBuilder(items: slides, totalEntriesOverride: 9).build(), .pptx))
        XCTAssertNil(try pick(ZipBuilder(items: slides).build(), .pptx, limits: DocumentTextLimits(maxZipEntries: 0)))
        XCTAssertNil(try pick(ZipBuilder(items: slides).build(), .pptx, limits: DocumentTextLimits(maxZipDirectoryBytes: 10)))
        XCTAssertNil(try pick(Array(ZipBuilder(items: slides).build().dropLast(8)), .pptx))
    }

    func testPartWithALyingHeaderIsLeftOut() throws {
        let good = item("ppt/slides/slide2.xml", slide(run("Good")))
        let bytes = ZipBuilder(items: [item("ppt/slides/slide1.xml", slide(run("Bad")), method: 0), good]).build()
        // The first local header starts the file; each edit makes it disagree with the directory.
        for offset in [0, 8, 18, 22, 26, 30] {
            var forged = bytes
            forged[offset] ^= 0x01
            let parts = try XCTUnwrap(try pick(forged, .pptx), "offset \(offset)")
            XCTAssertEqual(DocumentText.parse(bytes: parts, kind: .pptx).text, "Good\n", "offset \(offset)")
        }
        // An encrypted flag in only one of the two headers.
        var locked = bytes
        locked[6] |= 0x01
        XCTAssertEqual(DocumentText.parse(bytes: try XCTUnwrap(try pick(locked, .pptx)), kind: .pptx).text, "Good\n")
        // Sizes may be left to a data descriptor, with that flag set, but not contradict the directory.
        var streamed = bytes
        streamed[6] |= 0x08
        for offset in 18..<26 { streamed[offset] = 0 }
        let parts = try XCTUnwrap(try pick(streamed, .pptx))
        XCTAssertEqual(DocumentText.parse(bytes: parts, kind: .pptx).text, "Bad\nGood\n")
        streamed[18] = 5
        XCTAssertEqual(DocumentText.parse(bytes: try XCTUnwrap(try pick(streamed, .pptx)), kind: .pptx).text, "Good\n")
    }

    func testPartsSharingBytesAreRefused() throws {
        // Slide 1 is stored and holds a complete copy of slide 2's header and data.
        let second = item("ppt/slides/slide2.xml", slide(run("Inner")), method: 0)
        let inner = Array(ZipBuilder(items: [second]).build().prefix(30 + second.name.utf8.count + second.content.count))
        var bytes = ZipBuilder(items: [item("ppt/slides/slide1.xml", inner, method: 0), second]).build()
        XCTAssertNotNil(try pick(bytes, .pptx), "side by side they are fine")
        // Point slide 2's directory entry at the copy inside slide 1.
        let entries = try ZipArchiveReader(bytes: bytes, maxEntries: 9).entries
        let directory = entries[1].localHeaderOffset + inner.count
        let offsetField = directory + 46 + entries[0].name.utf8.count + 42
        bytes.replaceSubrange(offsetField..<(offsetField + 4), with: ZipBuilder.le32(UInt32(30 + entries[0].name.utf8.count)))
        XCTAssertEqual(try ZipArchiveReader(bytes: bytes, maxEntries: 9).entries[1].localHeaderOffset, 30 + entries[0].name.utf8.count)
        XCTAssertNil(try pick(bytes, .pptx))
    }

    func testOnlyOneFormOfAlternateContentIsRead() throws {
        let mc = "xmlns:mc=\"http://schemas.openxmlformats.org/markup-compatibility/2006\""
        let twice = "<mc:AlternateContent \(mc)><mc:Choice Requires=\"x\">\(run("New"))</mc:Choice>"
            + "<mc:Choice Requires=\"y\">\(run("Newer"))</mc:Choice><mc:Fallback>\(run("Old"))<a:br/></mc:Fallback></mc:AlternateContent>"
        let nested = "<mc:AlternateContent \(mc)><mc:Fallback>\(twice)\(run(" kept"))</mc:Fallback></mc:AlternateContent>"
        XCTAssertEqual(
            try text([item("ppt/slides/slide1.xml", slide(twice, nested, run("After")))], .pptx), "New\nNew kept\nAfter\n")
    }

    func testUnsafeOrDamagedPartsAreSkippedAndOthersKept() throws {
        // A slide that reads fine without its document type declaration.
        let plain = String(decoding: slide(run("Declared")), as: UTF8.self)
        XCTAssertEqual(try text([item("ppt/slides/slide1.xml", Array(plain.utf8))], .pptx), "Declared\n")
        let doctype = Array(plain.replacingOccurrences(of: "<p:sld", with: "<!DOCTYPE sld [<!ENTITY x \"y\">]><p:sld").utf8)
        let found = try text([
            item("ppt/slides/slide1.xml", slide(run("One"))), item("ppt/slides/slide2.xml", doctype),
            item("ppt/slides/slide3.xml", Array("<p:sld".utf8)),
            ZipBuilder.Item(name: "ppt/slides/slide4.xml", content: slide(run("Encrypted")), flags: 1),
            ZipBuilder.Item(name: "ppt/slides/slide5.xml", content: slide(run("Lies")), declaredUncompressedSize: 5),
            ZipBuilder.Item(name: "ppt/slides/slide6.xml", content: slide(run("Huge")), declaredUncompressedSize: 1 << 30),
            item("ppt/slides/slide7.xml", slide(run("Seven"))),
        ], .pptx)
        XCTAssertEqual(found, "One\nSeven\n")
    }

    func testLimitsKeepWhatWasRead() throws {
        let items = (1...5).map { item("ppt/slides/slide\($0).xml", slide(run("Slide \($0)"))) }
        XCTAssertEqual(try text(items, .pptx, limits: DocumentTextLimits(maxTextBytes: 10)), "Slide 1\nSl")
        // A character that doesn't fit ends the text; nothing later slips into the space it left.
        let wide = [item("ppt/slides/slide1.xml", slide(run("abc東"))), item("ppt/slides/slide2.xml", slide(run("x")))]
        XCTAssertEqual(try text(wide, .pptx, limits: DocumentTextLimits(maxTextBytes: 5)), "abc")
        XCTAssertEqual(try text(wide, .pptx, limits: DocumentTextLimits(maxTextBytes: 6)), "abc東")
        XCTAssertEqual(try text(wide, .pptx, limits: DocumentTextLimits(maxTextBytes: 7)), "abc東\n")
        let one = slide(run("Slide 1")).count
        XCTAssertEqual(try text(items, .pptx, limits: DocumentTextLimits(maxTotalXMLBytes: one * 2 + 5)), "Slide 1\nSlide 2\n")
        // Only as much as fits is copied, earlier slides first.
        let copied = try XCTUnwrap(try pick(ZipBuilder(items: items).build(), .pptx, limits: DocumentTextLimits(maxFileBytes: 900)))
        XCTAssertLessThanOrEqual(copied.count, 900)
        XCTAssertTrue(DocumentText.parse(bytes: copied, kind: .pptx).text?.hasPrefix("Slide 1\n") == true)
    }

    func testBrokenPartsUseUpTheAllowance() {
        // Each declares a small size but inflates to 1 MB; five of them exceed a 3 MB total.
        let bomb = [UInt8](repeating: 0x20, count: 1 << 20)
        let items = (1...5).map { ZipBuilder.Item(name: "ppt/slides/slide\($0).xml", content: bomb, declaredUncompressedSize: 100) }
            + [item("ppt/slides/slide6.xml", slide(run("After")))]
        let bytes = ZipBuilder(items: items).build()
        XCTAssertEqual(DocumentText.parse(bytes: bytes, kind: .pptx).text, "After\n")
        XCTAssertEqual(DocumentText.parse(bytes: bytes, kind: .pptx, limits: DocumentTextLimits(maxTotalXMLBytes: 3 << 20)), .noText)
    }

    func testStopsWorkingOnceTheTextIsFull() {
        let bytes = ZipBuilder(items: (1...50).map { item("ppt/slides/slide\($0).xml", slide(run("Slide \($0)"))) }).build()
        func clockReads(maxTextBytes: Int) -> Int {
            var calls = 0
            _ = OfficeTextParser.text(from: bytes, kind: .pptx, limits: DocumentTextLimits(maxTextBytes: maxTextBytes)) {
                calls += 1
                return ContinuousClock().now
            }
            return calls
        }
        // The clock is read for every part that is worked on.
        for full in [8, 10] { XCTAssertLessThan(clockReads(maxTextBytes: full), 12) }
        XCTAssertGreaterThan(clockReads(maxTextBytes: 10_000), 50)
    }

    func testTimeLimitKeepsTextAndOtherwiseAsksForAnotherTry() {
        let bytes = ZipBuilder(items: (1...3).map { item("ppt/slides/slide\($0).xml", slide(run("Slide \($0)"))) }).build()
        let start = ContinuousClock().now
        var calls = 0
        // Time passes with every look at the clock.
        func read(secondsPerCall: Int) -> (text: String?, timedOut: Bool) {
            calls = 0
            return OfficeTextParser.text(from: bytes, kind: .pptx, limits: DocumentTextLimits()) {
                calls += 1
                return start.advanced(by: .seconds(calls * secondsPerCall))
            }
        }
        let some = read(secondsPerCall: 2)
        XCTAssertTrue(some.timedOut)
        XCTAssertEqual(some.text, "Slide 1\nSlide 2\n")
        XCTAssertEqual(DocumentText.result(for: some.text, timedOut: true), .text("Slide 1\nSlide 2\n"))
        let none = read(secondsPerCall: 20)
        XCTAssertEqual(DocumentText.result(for: none.text, timedOut: none.timedOut), .timedOut)
    }

    // MARK: Which files, and reading them once more

    func testExtensions() {
        for name in ["pptx", "PPTX", "ppsx", "pptm"] { XCTAssertEqual(DocumentText.kind(forPathExtension: name), .pptx) }
        for name in ["xlsx", "XLSM"] { XCTAssertEqual(DocumentText.kind(forPathExtension: name), .xlsx) }
        for name in ["ppt", "xls", "doc", ""] { XCTAssertNil(DocumentText.kind(forPathExtension: name)) }
    }

    func testIndexTokenChangesOnlyForOfficeFilesAndStaysFixed() {
        for token in [1, 2, 0x4F46_4649_4345_0001, ~0x4F46_4649_4345_0001, UInt64.max - 1] as [UInt64] {
            for name in ["pptx", "XLSX", "ppsx"] {
                let mixed = DocumentText.indexToken(token, forPathExtension: name)
                XCTAssertNotEqual(mixed, token)
                XCTAssertNotEqual(mixed, 0)
                XCTAssertNotEqual(mixed, UInt64.max)
                XCTAssertEqual(mixed, DocumentText.indexToken(token, forPathExtension: name))
            }
            for name in ["pdf", "docx", "txt", ""] { XCTAssertEqual(DocumentText.indexToken(token, forPathExtension: name), token) }
        }
    }
}
