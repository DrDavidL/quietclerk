import Foundation
import PDFKit
import XCTest

@testable import DocumentText

final class PDFExtractionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = try TestDocuments.temporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    private func pdf(_ pages: [String]) -> URL {
        let url = directory.appendingPathComponent("note.pdf")
        TestDocuments.makePDF(pages: pages, at: url)
        return url
    }

    func testExtractsTextFromEveryPage() throws {
        let url = pdf(["Synthetic asthma plan", "Second page metoprolol", "Third page ankle"])
        let text = try XCTUnwrap(extract(url).text)
        XCTAssertTrue(text.contains("asthma"))
        XCTAssertTrue(text.contains("metoprolol"))
        XCTAssertTrue(text.contains("ankle"))
    }

    func testStopsAtPageLimit() throws {
        let url = pdf(["first alpha", "second bravo", "third charlie"])
        var limits = DocumentTextLimits()
        limits.maxPDFPages = 2
        let text = try XCTUnwrap(extract(url, limits: limits).text)
        XCTAssertTrue(text.contains("bravo"))
        XCTAssertFalse(text.contains("charlie"))
    }

    func testStopsAtTextLimit() throws {
        let url = pdf(["abcdefghijklmnopqrstuvwxyz"])
        var limits = DocumentTextLimits()
        limits.maxTextBytes = 10
        let text = try XCTUnwrap(extract(url, limits: limits).text)
        XCTAssertLessThanOrEqual(text.utf8.count, 10)
    }

    func testSpentTimeBudgetIsTimedOutNotNoText() {
        let url = pdf(["timing check"])
        var limits = DocumentTextLimits()
        limits.pdfTimeBudget = .zero
        XCTAssertEqual(extract(url, limits: limits), .timedOut)
    }

    func testDeadlinePassedDuringLastPageIsTimedOut() throws {
        // A single blank page whose extraction "takes" past the deadline: no text, timed out.
        let url = pdf([""])
        let bytes = [UInt8](try Data(contentsOf: url))
        let start = ContinuousClock().now
        var calls = 0
        let clock: () -> ContinuousClock.Instant = {
            calls += 1
            // First reading sets the deadline, second is before the page, later ones are after it.
            return calls <= 2 ? start : start.advanced(by: .seconds(60))
        }
        let result = DocumentText.pdfText(from: bytes, limits: DocumentTextLimits(), now: clock)
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(DocumentText.result(for: result.text, timedOut: result.timedOut), .timedOut)
    }

    func testOnlyUsableTextAvoidsTimedOut() {
        // Whitespace-only text gathered before the deadline is no text.
        XCTAssertEqual(DocumentText.result(for: " \n\t\u{0} ", timedOut: true), .timedOut)
        XCTAssertEqual(DocumentText.result(for: nil, timedOut: true), .timedOut)
        XCTAssertEqual(DocumentText.result(for: " ", timedOut: false), .noText)
        XCTAssertEqual(DocumentText.result(for: "partial", timedOut: true), .text("partial"))
    }

    func testLockedPDFYieldsNothing() throws {
        let plain = pdf(["locked synthetic text"])
        let document = try XCTUnwrap(PDFDocument(url: plain))
        let locked = directory.appendingPathComponent("locked.pdf")
        XCTAssertTrue(
            document.write(to: locked, withOptions: [.userPasswordOption: "u", .ownerPasswordOption: "o"]))
        XCTAssertEqual(extract(locked), .noText)
    }

    func testJunkPDFYieldsNothing() throws {
        let url = directory.appendingPathComponent("junk.pdf")
        try Data((0..<4_096).map { UInt8(truncatingIfNeeded: $0 &* 31) }).write(to: url)
        XCTAssertEqual(extract(url), .noText)
    }

    func testRefusesFilesOverSizeLimit() {
        let url = pdf(["small"])
        var limits = DocumentTextLimits()
        limits.maxFileBytes = TestDocuments.size(of: url) - 1
        XCTAssertEqual(extract(url, limits: limits), .noText)
    }

    func testRunsOffTheMainThread() throws {
        let url = pdf(["background thread check"])
        let done = expectation(description: "extracted")
        DispatchQueue.global(qos: .utility).async {
            XCTAssertFalse(Thread.isMainThread)
            XCTAssertTrue(extract(url).text?.contains("background") == true)
            done.fulfill()
        }
        wait(for: [done], timeout: 30)
    }
}

final class FileReadingTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = try TestDocuments.temporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        try? FileManager.default.removeItem(at: directory)
    }

    func testCapIsEnforcedWhileReading() throws {
        let url = directory.appendingPathComponent("big.pdf")
        try Data(repeating: 0x41, count: 10_000).write(to: url)
        XCTAssertEqual(FileReader.read(url, maxBytes: 9_999), .permanentFailure)
        guard case .bytes(let bytes) = FileReader.read(url, maxBytes: 10_000) else {
            return XCTFail("expected bytes")
        }
        XCTAssertEqual(bytes.count, 10_000)
    }

    func testCapHoldsWhenFileGrowsAfterStat() {
        // The file reported 10 bytes, then delivered 3 chunks of 6: the third chunk passes the cap.
        var chunks: [[UInt8]] = [[UInt8](repeating: 1, count: 6), [UInt8](repeating: 2, count: 6), [], ]
        var served = 0
        let result = FileReader.accumulate(maxBytes: 10, expectedBytes: 10) {
            defer { served += 1 }
            return chunks.isEmpty ? [] : chunks.removeFirst()
        }
        XCTAssertEqual(result, .permanentFailure)
        XCTAssertEqual(served, 2, "stops at the chunk that crosses the cap")
        XCTAssertEqual(FileReader.accumulate(maxBytes: 10, expectedBytes: 0) { nil }, .transientFailure)
    }

    func testDoesNotOpenWhenPolicyCannotBeSet() throws {
        let url = directory.appendingPathComponent("plain.pdf")
        try Data("%PDF".utf8).write(to: url)
        let saved = FileReader.policy
        defer { FileReader.policy = saved }
        var opened = false
        FileReader.policy = .init(get: { 0 }, set: { _ in -1 })
        let result = FileReader.withoutMaterializing(otherwise: FileReader.ReadResult.transientFailure) {
            opened = true
            return .permanentFailure
        }
        XCTAssertEqual(result, .transientFailure)
        XCTAssertFalse(opened)
        XCTAssertEqual(FileReader.read(url, maxBytes: 100), .transientFailure)
    }

    func testRestoresPreviousPolicy() {
        let saved = FileReader.policy
        defer { FileReader.policy = saved }
        var current: Int32 = 0
        FileReader.policy = .init(get: { current }, set: { current = $0; return 0 })
        _ = FileReader.withoutMaterializing(otherwise: 0) {
            XCTAssertEqual(current, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
            return 0
        }
        XCTAssertEqual(current, 0)
    }

    func testReadsOnlyRequestedRanges() throws {
        let url = directory.appendingPathComponent("long.txt")
        try Data((0..<100).map { UInt8($0) }).write(to: url)
        let result = FileReader.read(url, maxBytes: 1_000) { size in
            XCTAssertEqual(size, 100)
            return [0..<4, 96..<200]
        }
        XCTAssertEqual(result, .chunks([[0, 1, 2, 3], [96, 97, 98, 99]]))
        XCTAssertEqual(FileReader.read(url, maxBytes: 1_000) { _ in nil }, .chunks([Array(0..<100)]))
        XCTAssertEqual(FileReader.read(url, maxBytes: 99) { _ in nil }, .permanentFailure)
        // Ranges may sample a file larger than the budget, as long as what is read fits.
        XCTAssertEqual(FileReader.read(url, maxBytes: 10) { _ in [0..<5, 95..<100] }, .chunks([[0, 1, 2, 3, 4], [95, 96, 97, 98, 99]]))
        XCTAssertEqual(FileReader.read(url, maxBytes: 10) { _ in [0..<6, 94..<100] }, .permanentFailure)
        XCTAssertEqual(FileReader.read(url, maxBytes: 10) { _ in [0..<Int.max, 0..<Int.max] }, .permanentFailure)
        XCTAssertEqual(
            FileReader.read(directory.appendingPathComponent("gone.txt"), maxBytes: 10) { _ in nil },
            .permanentFailure)
    }

    func testFileVersionTokenIsDeterministic() {
        // Fixed inputs give a fixed value in every process (FNV-1a, not a seeded hasher).
        let token = FileVersion.token(device: 16_777_220, inode: 123_456, modificationNanoseconds: 789)
        XCTAssertEqual(token, FileVersion.token(device: 16_777_220, inode: 123_456, modificationNanoseconds: 789))
        XCTAssertEqual(token, 0x3514_A0FF_245A_AD65)  // computed independently (Python FNV-1a)
        XCTAssertNotEqual(token, FileVersion.token(device: 16_777_220, inode: 123_456, modificationNanoseconds: 790))
        // 0 means unknown and UInt64.max marks a pending index entry; neither is a real token.
        XCTAssertEqual(FileVersion.reservingSpecialValues(0), 1)
        XCTAssertEqual(FileVersion.reservingSpecialValues(UInt64.max), UInt64.max - 1)
        XCTAssertEqual(FileVersion.reservingSpecialValues(42), 42)
        XCTAssertNotEqual(token, FileVersion.token(device: 16_777_220, inode: 123_457, modificationNanoseconds: 789))
        XCTAssertNotEqual(FileVersion.token(device: 0, inode: 0, modificationNanoseconds: 0), 0)
    }

    func testIsGoneHonoursExactSpelling() throws {
        let folder = directory.appendingPathComponent("Folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let original = folder.appendingPathComponent("Report.txt")
        try Data("x".utf8).write(to: original)
        XCTAssertFalse(FileReader.isGone(original.path, under: directory.path))

        // Case-only rename: the old spelling still resolves on a case-insensitive volume.
        let renamed = folder.appendingPathComponent("report.txt")
        let temporary = folder.appendingPathComponent("tmp.txt")
        try FileManager.default.moveItem(at: original, to: temporary)
        try FileManager.default.moveItem(at: temporary, to: renamed)
        XCTAssertTrue(FileReader.isGone(original.path, under: directory.path))
        XCTAssertFalse(FileReader.isGone(renamed.path, under: directory.path))

        // A renamed folder makes everything under its old spelling gone.
        let newFolder = directory.appendingPathComponent("folder", isDirectory: true)
        let temporaryFolder = directory.appendingPathComponent("tmpdir", isDirectory: true)
        try FileManager.default.moveItem(at: folder, to: temporaryFolder)
        try FileManager.default.moveItem(at: temporaryFolder, to: newFolder)
        XCTAssertTrue(FileReader.isGone(renamed.path, under: directory.path))
        XCTAssertTrue(FileReader.isGone(directory.appendingPathComponent("missing.txt").path, under: directory.path))
        // Outside the root: never claimed gone unless it truly does not exist.
        XCTAssertFalse(FileReader.isGone(directory.path, under: newFolder.path))
    }

    /// Directory names as raw bytes, read with libc directly rather than through the code under test.
    private func storedNames(in directory: URL) throws -> [[UInt8]] {
        let handle = try XCTUnwrap(opendir(directory.path))
        defer { closedir(handle) }
        var names: [[UInt8]] = []
        let offset = try XCTUnwrap(MemoryLayout<dirent>.offset(of: \dirent.d_name))
        while let entry = readdir(handle) {
            // Only d_namlen bytes: a readdir record is shorter than the full d_name tuple.
            let start = UnsafeRawPointer(entry).advanced(by: offset)
            names.append(Array(UnsafeRawBufferPointer(start: start, count: Int(entry.pointee.d_namlen))))
        }
        return names
    }

    /// Writes `cafe\u{301}.txt` (NFD) under `folder` and returns the NFC and NFD paths, skipping
    /// the test unless the volume keeps the NFD bytes and resolves the NFC spelling to the same
    /// file (APFS does both); otherwise the byte comparison would not be exercised.
    private func makeNormalizationPair(in folder: URL) throws -> (nfc: String, nfd: String) {
        let nfc = "caf\u{E9}.txt"
        let nfd = "cafe\u{301}.txt"
        XCTAssertEqual(nfc, nfd)
        XCTAssertNotEqual(Array(nfc.utf8), Array(nfd.utf8))
        let nfdPath = folder.path + "/" + nfd
        let fd = open(nfdPath, O_CREAT | O_WRONLY | O_EXCL, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        close(fd)
        let names = try storedNames(in: folder)
        try XCTSkipUnless(names.contains(Array(nfd.utf8)), "volume did not keep the NFD spelling")
        var info = stat()
        try XCTSkipUnless(lstat(folder.path + "/" + nfc, &info) == 0, "volume does not resolve the NFC spelling")
        return (folder.path + "/" + nfc, nfdPath)
    }

    func testIsGoneComparesNameBytes() throws {
        let pair = try makeNormalizationPair(in: directory)
        XCTAssertFalse(FileReader.isGone(pair.nfd, under: directory.path))
        // lstat finds the NFC spelling, but no entry has those bytes.
        XCTAssertTrue(FileReader.isGone(pair.nfc, under: directory.path))
        // The same holds for a folder component, and with a trailing slash on the root.
        let folder = directory.appendingPathComponent("d\u{E9}j\u{E0}", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let inner = folder.appendingPathComponent("inner.txt")
        try Data("x".utf8).write(to: inner)
        XCTAssertFalse(FileReader.isGone(inner.path, under: directory.path + "/"))
    }

    func testEquivalentSpellingMatchesCanonicalEquivalenceOnly() throws {
        let pair = try makeNormalizationPair(in: directory)
        // The NFC spelling is gone byte-wise but canonically equivalent to the live NFD file.
        XCTAssertTrue(FileReader.hasEquivalentSpelling(pair.nfc, under: directory.path))
        XCTAssertTrue(FileReader.hasEquivalentSpelling(pair.nfd, under: directory.path))
        // A case-only variant is a different String key: its records do not belong to the file.
        XCTAssertFalse(FileReader.hasEquivalentSpelling(directory.path + "/CAF\u{C9}.txt", under: directory.path))
        XCTAssertFalse(FileReader.hasEquivalentSpelling(directory.path + "/missing.txt", under: directory.path))
        // Outside the root: never claimed.
        XCTAssertFalse(FileReader.hasEquivalentSpelling(directory.path, under: pair.nfd))
    }

    func testEquivalentSpellingTreatsReplacedFoldersAsAbsent() throws {
        // A folder replaced by a regular file: its former children are gone, not "unknown".
        let folder = directory.appendingPathComponent("was-folder")
        try Data("now a file".utf8).write(to: folder)
        let child = folder.appendingPathComponent("child.txt").path
        XCTAssertTrue(FileReader.isGone(child, under: directory.path))
        XCTAssertFalse(FileReader.hasEquivalentSpelling(child, under: directory.path))
        guard case .absent = FileReader.rawEntries(of: folder.path) else { return XCTFail("expected absent") }
        guard case .absent = FileReader.rawEntries(of: directory.appendingPathComponent("nope").path) else {
            return XCTFail("expected absent")
        }
        // A folder that cannot be read: records are kept (counts as a match).
        let locked = directory.appendingPathComponent("unreadable", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: false)
        try Data("x".utf8).write(to: locked.appendingPathComponent("inside.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        guard case .unreadable = FileReader.rawEntries(of: locked.path) else { return XCTFail("expected unreadable") }
        XCTAssertTrue(FileReader.hasEquivalentSpelling(locked.path + "/inside.txt", under: directory.path))
        // The listing closure is the only directory access: the root, then the replaced folder.
        var listed: [String] = []
        _ = FileReader.hasEquivalentSpelling(child, under: directory.path) { listed.append($0); return FileReader.rawEntries(of: $0) }
        XCTAssertEqual(listed, [directory.path, folder.path])
    }

    func testRawEntriesReadsManyNames() throws {
        // Enough entries to fill several readdir buffers, with names of varied length.
        let folder = directory.appendingPathComponent("many", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        var expected = Set<[UInt8]>()
        for index in 0..<600 {
            let name = String(repeating: "n", count: 1 + index % 200) + "-\(index)"
            FileManager.default.createFile(atPath: folder.path + "/" + name, contents: nil)
            expected.insert(Array(name.utf8))
        }
        guard case .entries(let names) = FileReader.rawEntries(of: folder.path) else { return XCTFail("expected entries") }
        XCTAssertEqual(Set(names), expected)
        XCTAssertEqual(Set(try storedNames(in: folder)).subtracting([[0x2E], [0x2E, 0x2E]]), expected)
    }

    func testStampedReadReportsTheOpenedFile() throws {
        let url = directory.appendingPathComponent("stamp.txt")
        try Data("abc".utf8).write(to: url)
        let (result, stamp) = FileReader.readStamped(url, maxBytes: 100)
        XCTAssertEqual(result, .bytes(Array("abc".utf8)))
        XCTAssertEqual(stamp, FileStamp.of(path: url.path))
        XCTAssertEqual(stamp?.size, 3)
        // Replacing the file changes the stamp (new inode).
        try FileManager.default.removeItem(at: url)
        try Data("abd".utf8).write(to: url)
        XCTAssertNotEqual(FileReader.readStamped(url, maxBytes: 100).1, stamp)
        XCTAssertNotNil(FileReader.readStamped(url, maxBytes: 100) { _ in [0..<1] }.1)
        XCTAssertEqual(stamp?.isRegularFile, true)
        XCTAssertEqual(FileStamp.lookup(path: url.path), .stamp(try XCTUnwrap(FileStamp.of(path: url.path))))
        // A broken symlink is not missing, but has no stamp; a deleted path is missing.
        let link = directory.appendingPathComponent("broken-link")
        try FileManager.default.createSymbolicLink(atPath: link.path, withDestinationPath: "/nonexistent/target")
        XCTAssertNil(FileStamp.of(path: link.path))
        XCTAssertFalse(FileStamp.isMissing(path: link.path))
        XCTAssertEqual(FileStamp.lookup(path: link.path), .unopenable)
        XCTAssertEqual(FileStamp.lookup(path: directory.appendingPathComponent("gone").path), .missing)
        // No search permission on the folder: a transient failure, not "missing" or "unopenable".
        let locked = directory.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: locked.appendingPathComponent("inside.txt"))
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: locked.path) }
        XCTAssertEqual(FileStamp.lookup(path: locked.appendingPathComponent("inside.txt").path), .transientFailure)
        // A link whose target is behind a locked folder (EACCES), like one pointing outside the
        // folders the sandbox grants (EPERM), stays unreachable: settled by name, not retried.
        let intoLocked = directory.appendingPathComponent("into-locked")
        try FileManager.default.createSymbolicLink(
            atPath: intoLocked.path, withDestinationPath: locked.appendingPathComponent("inside.txt").path)
        XCTAssertEqual(FileStamp.lookup(path: intoLocked.path), .unopenable)
        // A path longer than PATH_MAX never resolves.
        let overLong = directory.path + "/" + Array(repeating: "x", count: 1100).joined()
        XCTAssertEqual(FileStamp.lookup(path: overLong), .unopenable)
        XCTAssertTrue(FileStamp.isMissing(path: directory.appendingPathComponent("gone").path))
        XCTAssertEqual(FileStamp.of(path: directory.path)?.isRegularFile, false)
        // A refused file still reports the stamp of what was opened.
        XCTAssertNotNil(FileReader.readStamped(url, maxBytes: 1).1)
        XCTAssertNil(FileReader.readStamped(directory.appendingPathComponent("absent"), maxBytes: 1).1)
    }

    func testRefusesNonRegularFiles() throws {
        let fifo = directory.appendingPathComponent("pipe.pdf")
        XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
        XCTAssertEqual(FileReader.read(fifo, maxBytes: 1_000), .permanentFailure)
        let folder = directory.appendingPathComponent("folder.docx", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        XCTAssertEqual(FileReader.read(folder, maxBytes: 1_000), .permanentFailure)
    }

    func testMissingFileIsPermanent() {
        XCTAssertEqual(FileReader.read(directory.appendingPathComponent("gone.pdf"), maxBytes: 1_000), .permanentFailure)
    }

    func testUnreadableFileIsRetried() throws {
        let url = directory.appendingPathComponent("locked.docx")
        try Data([1, 2, 3]).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: url.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        XCTAssertEqual(FileReader.read(url, maxBytes: 1_000), .transientFailure)
    }

    func testUnsupportedExtension() {
        XCTAssertNil(DocumentText.kind(forPathExtension: "txt"))
        XCTAssertEqual(DocumentText.kind(forPathExtension: "PDF"), .pdf)
        XCTAssertNil(DocumentText.kind(forPathExtension: "doc"))
        XCTAssertEqual(FileReader.residency(of: directory), .resident)
        XCTAssertEqual(FileReader.residency(of: directory.appendingPathComponent("missing")), .unknown)
    }
}

final class DOCXExtractionTests: XCTestCase {
    private var directory: URL!

    override func setUpWithError() throws {
        directory = try TestDocuments.temporaryDirectory()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: directory)
    }

    func testReadsAppleWrittenDOCX() throws {
        let url = directory.appendingPathComponent("memo.docx")
        try TestDocuments.makeAppleDOCX(text: "Synthetic memo on hypertension.\nSecond line.", at: url)
        let text = try XCTUnwrap(extract(url).text)
        XCTAssertTrue(text.contains("Synthetic memo on hypertension."))
        XCTAssertTrue(text.contains("Second line."))
    }

    func testReadsZipToolDOCXWithRunsTabsAndBreaks() throws {
        let body = """
            <w:p><w:pPr><w:tabs><w:tab w:val="left" w:pos="720"/></w:tabs></w:pPr>\
            <w:r><w:t>Split</w:t></w:r><w:r><w:t xml:space="preserve"> run</w:t></w:r>\
            <w:r><w:tab/><w:t>tabbed</w:t></w:r><w:r><w:br/><w:t>broken</w:t></w:r></w:p>\
            <w:p><w:del><w:r><w:delText>removed words</w:delText></w:r></w:del>\
            <w:r><w:t>Second paragraph</w:t></w:r></w:p>
            """
        let url = directory.appendingPathComponent("tool.docx")
        try TestDocuments.makeZipToolDOCX(documentXML: TestDocuments.wordDocument(body: body), at: url)
        let text = try XCTUnwrap(extract(url).text)
        XCTAssertEqual(text, "Split run\ttabbed\nbroken\nSecond paragraph\n")
    }

    func testIgnoresOtherNamespacePrefixesCorrectly() throws {
        let xml = """
            <?xml version="1.0"?><doc:document xmlns:doc="http://schemas.openxmlformats.org/wordprocessingml/2006/main">\
            <doc:body><doc:p><doc:r><doc:t>Prefix independent</doc:t></doc:r></doc:p></doc:body></doc:document>
            """
        XCTAssertEqual(
            DOCXTextParser.text(fromDocumentXML: Array(xml.utf8), maxTextBytes: 1_000),
            "Prefix independent\n")
    }

    func testReadsCDATAText() {
        let xml = TestDocuments.wordDocument(body: "<w:p><w:r><w:t><![CDATA[cdata words & more]]></w:t></w:r></w:p>")
        XCTAssertEqual(DOCXTextParser.text(fromDocumentXML: Array(xml.utf8), maxTextBytes: 1_000), "cdata words & more\n")
    }

    func testCutsTextOnCharacterBoundary() {
        let xml = TestDocuments.wordDocument(body: "<w:p><w:r><w:t>caf\u{E9}s and more</w:t></w:r></w:p>")
        // "caf" is 3 bytes and "é" is 2, so a 4-byte budget must stop before "é".
        XCTAssertEqual(DOCXTextParser.text(fromDocumentXML: Array(xml.utf8), maxTextBytes: 4), "caf")
    }

    func testRefusesDocumentTypeDeclarations() {
        let withDTD = """
            <?xml version="1.0"?><!DOCTYPE w:document [<!ENTITY a "aaaa">]>\
            <w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"/>
            """
        let afterComment = "<?xml version=\"1.0\"?><!-- " + String(repeating: "x", count: 2_000)
            + " --><!DOCTYPE x><x/>"
        XCTAssertNil(DOCXTextParser.text(fromDocumentXML: Array(withDTD.utf8), maxTextBytes: 1_000))
        XCTAssertNil(DOCXTextParser.text(fromDocumentXML: Array(afterComment.utf8), maxTextBytes: 1_000))
        XCTAssertFalse(DOCXTextParser.declaresDocumentType(Array(TestDocuments.wordDocument(body: "").utf8)))
    }

    func testRefusesNonUTF8Encodings() {
        let latin1 = "<?xml version=\"1.0\" encoding=\"ISO-8859-1\"?><w:document/>"
        XCTAssertNil(DOCXTextParser.text(fromDocumentXML: Array(latin1.utf8), maxTextBytes: 1_000))
        let utf16 = [UInt8]([0xFF, 0xFE]) + Array("<\u{0}?\u{0}x\u{0}".utf8)
        XCTAssertNil(DOCXTextParser.text(fromDocumentXML: utf16, maxTextBytes: 1_000))
        let explicitUTF8 = TestDocuments.wordDocument(body: "<w:p><w:r><w:t>ok</w:t></w:r></w:p>")
            .replacingOccurrences(of: "encoding=\"UTF-8\"", with: "encoding='utf-8'")
        XCTAssertEqual(DOCXTextParser.text(fromDocumentXML: Array(explicitUTF8.utf8), maxTextBytes: 1_000), "ok\n")
        let multiline = "<?xml version=\"1.0\"\r\n encoding\n=\r\n\"UTF-8\"?>"
            + "<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\">"
            + "<w:body><w:p><w:r><w:t>multiline</w:t></w:r></w:p></w:body></w:document>"
        XCTAssertEqual(DOCXTextParser.text(fromDocumentXML: Array(multiline.utf8), maxTextBytes: 1_000), "multiline\n")
        // A leading stylesheet instruction is not the XML declaration, and "encoding" inside a
        // file name is not the encoding attribute.
        let stylesheet = "<?xml-stylesheet href=\"my-encoding.xsl\"?>"
            + "<w:document xmlns:w=\"http://schemas.openxmlformats.org/wordprocessingml/2006/main\">"
            + "<w:body><w:p><w:r><w:t>styled</w:t></w:r></w:p></w:body></w:document>"
        XCTAssertEqual(DOCXTextParser.text(fromDocumentXML: Array(stylesheet.utf8), maxTextBytes: 1_000), "styled\n")
        let nameInValue = "<?xml version=\"1.0\" standalone=\"encoding\"?><x/>"
        XCTAssertTrue(DOCXTextParser.isUTF8(Array(nameInValue.utf8)))
        let bom = [UInt8]([0xEF, 0xBB, 0xBF]) + Array(TestDocuments.wordDocument(body: "").utf8)
        XCTAssertTrue(DOCXTextParser.isUTF8(bom))
        // EBCDIC "<?xml" (0x4C 0x6F 0xA7 0x94) does not start with an ASCII "<".
        XCTAssertFalse(DOCXTextParser.isUTF8([0x4C, 0x6F, 0xA7, 0x94, 0x93]))
    }

    func testMissingDocumentPartYieldsNothing() throws {
        let url = directory.appendingPathComponent("empty.docx")
        let archive = ZipBuilder(items: [.init(name: "word/other.xml", content: Array("<x/>".utf8))]).build()
        try Data(archive).write(to: url)
        XCTAssertEqual(extract(url), .noText)
    }
}

final class ZipArchiveReaderTests: XCTestCase {
    private let document = Array(TestDocuments.wordDocument(body: "<w:p><w:r><w:t>hi</w:t></w:r></w:p>").utf8)

    private func read(_ builder: ZipBuilder, maxEntries: Int = 100, maxBytes: Int = 1 << 20) throws -> [UInt8] {
        let reader = try ZipArchiveReader(bytes: builder.build(), maxEntries: maxEntries)
        return try reader.contents(of: "word/document.xml", maxBytes: maxBytes)
    }

    private func assertFailure(
        _ expected: ZipArchiveReader.Failure, file: StaticString = #filePath, line: UInt = #line,
        _ body: () throws -> Void
    ) {
        XCTAssertThrowsError(try body(), file: file, line: line) { error in
            XCTAssertEqual(error as? ZipArchiveReader.Failure, expected, file: file, line: line)
        }
    }

    func testReadsDeflatedAndStoredEntries() throws {
        XCTAssertEqual(try read(ZipBuilder(items: [.init(name: "word/document.xml", content: document)])), document)
        XCTAssertEqual(
            try read(ZipBuilder(items: [.init(name: "word/document.xml", content: document, method: 0)])),
            document)
    }

    func testDeflateBombStopsAtRealOutputLimit() {
        // 4 MiB of one byte compresses to a few KiB and declares only 100 bytes.
        let bomb = [UInt8](repeating: UInt8(ascii: "a"), count: 4 << 20)
        let builder = ZipBuilder(items: [
            .init(name: "word/document.xml", content: bomb, declaredUncompressedSize: 100)
        ])
        XCTAssertLessThan(builder.build().count, 64 * 1024)
        assertFailure(.entryTooLarge) { _ = try read(builder, maxBytes: 1 << 20) }
    }

    func testDeclaredSizeOverLimitIsRefused() {
        let builder = ZipBuilder(items: [.init(name: "word/document.xml", content: document)])
        assertFailure(.entryTooLarge) { _ = try read(builder, maxBytes: document.count - 1) }
    }

    func testDeclaredSizeMismatchIsMalformed() {
        let builder = ZipBuilder(items: [
            .init(name: "word/document.xml", content: document, declaredUncompressedSize: 5)
        ])
        assertFailure(.malformed) { _ = try read(builder) }
    }

    func testRefusesTooManyEntries() {
        let items = (0..<5).map { ZipBuilder.Item(name: "f\($0)", content: [1]) }
        assertFailure(.tooManyEntries) { _ = try ZipArchiveReader(bytes: ZipBuilder(items: items).build(), maxEntries: 4) }
    }

    func testRefusesZip64() {
        var builder = ZipBuilder(items: [.init(name: "word/document.xml", content: document)])
        builder.zip64Locator = true
        assertFailure(.unsupported) { _ = try read(builder) }
    }

    func testRefusesCentralDirectoryOutsideBuffer() {
        var builder = ZipBuilder(items: [.init(name: "word/document.xml", content: document)])
        builder.centralOffsetOverride = 0x00FF_FFFF
        assertFailure(.malformed) { _ = try read(builder) }
    }

    func testRefusesEncryptedEntries() {
        let builder = ZipBuilder(items: [.init(name: "word/document.xml", content: document, flags: 1)])
        assertFailure(.unsupported) { _ = try read(builder) }
    }

    func testRefusesUnknownCompressionMethod() {
        let builder = ZipBuilder(items: [.init(name: "word/document.xml", content: document, method: 12)])
        assertFailure(.unsupported) { _ = try read(builder) }
    }

    func testRefusesNonZipData() {
        assertFailure(.notAZipArchive) { _ = try ZipArchiveReader(bytes: Array("plain text".utf8), maxEntries: 10) }
        assertFailure(.notAZipArchive) { _ = try ZipArchiveReader(bytes: [], maxEntries: 10) }
    }

    func testTruncatedDeflateStreamIsMalformed() {
        let compressed = ZipBuilder.deflate(document)
        assertFailure(.malformed) {
            _ = try ZipArchiveReader.inflate(compressed.prefix(compressed.count / 2), maxOutput: 1 << 20)
        }
    }

    func testMissingEntry() {
        let builder = ZipBuilder(items: [.init(name: "other.xml", content: document)])
        assertFailure(.entryNotFound) { _ = try read(builder) }
    }
}
