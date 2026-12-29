import Darwin
import XCTest
@testable import FinderCoreFFI

final class DateSortTests: XCTestCase {
    func testDateSortsThroughTheSwiftWrapper() throws {
        let dylibPath = FinderCoreFFI.defaultLibraryPath()
        guard FileManager.default.fileExists(atPath: dylibPath) else {
            throw XCTSkip("finder-core dylib not found at \(dylibPath). Build the Rust library first.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            FinderCore.close()
            try? FileManager.default.removeItem(at: directory)
        }
        XCTAssertTrue(FinderCore.initIndex(at: directory.path))

        func add(_ path: String, _ text: String, modified: Int64, created: Int64?, added: Int64?) {
            let meta = FinderCore.FileMeta(
                path: path, name: (path as NSString).lastPathComponent, ext: "txt",
                modifiedAt: modified, size: 1, inode: 0, dev: 0, createdAt: created, addedAt: added)
            XCTAssertTrue(FinderCore.addOrUpdate(meta: meta, content: text))
        }
        for i in 0..<20 {
            add("/Work/old\(i).txt", "budget budget budget", modified: Int64(i), created: Int64(i), added: Int64(i))
        }
        add("/Work/new.txt", "budget", modified: 5_000, created: -100, added: nil)
        XCTAssertTrue(FinderCore.commitAndRefresh())

        let modified = try FinderCore.search("budget", roots: ["/Work"], limit: 1, sort: .modified).get()
        XCTAssertEqual(modified.map(\.path), ["/Work/new.txt"])
        XCTAssertEqual(modified.first?.created, -100)
        XCTAssertNil(modified.first?.added)
        XCTAssertEqual(modified.first?.score, 0)

        let created = try FinderCore.search("budget", roots: ["/Work"], limit: 1, sort: .created).get()
        XCTAssertEqual(created.map(\.path), ["/Work/old19.txt"])
        let added = try FinderCore.search("budget", roots: ["/Work"], limit: 50, sort: .added).get()
        XCTAssertEqual(added.count, 21)
        XCTAssertEqual(added.last?.path, "/Work/new.txt", "unknown dates come last")

        let oldest = try FinderCore.search("budget", roots: ["/Work"], limit: 1, sort: .created, ascending: true).get()
        XCTAssertEqual(oldest.map(\.path), ["/Work/new.txt"], "-100 is the oldest creation date")

        let relevance = try FinderCore.search("budget", roots: ["/Work"], limit: 1).get()
        XCTAssertNotEqual(relevance.first?.path, "/Work/new.txt")
        XCTAssertGreaterThan(relevance.first?.score ?? 0, 0)

        // File types: with words, alone, in either case, and never outside the enabled folders.
        func paths(_ words: String, _ types: [String], roots: [String]?) throws -> [String] {
            try FinderCore.search(words, roots: roots, limit: 1, extensions: types).get().map(\.path)
        }
        XCTAssertEqual(try paths("new", ["pdf", "TXT"], roots: ["/Work"]), ["/Work/new.txt"])
        XCTAssertEqual(try paths("", ["txt"], roots: ["/Work"]), ["/Work/new.txt"], "newest first without words")
        XCTAssertEqual(try paths("budget", ["pdf"], roots: ["/Work"]), [])
        XCTAssertEqual(try paths("", ["txt"], roots: []), [], "no enabled folder finds nothing")
        XCTAssertEqual(try paths("", ["txt"], roots: ["/Elsewhere"]), [])
        for bad in ["", "t*", "txt\u{0}pdf"] {
            XCTAssertThrowsError(try paths("budget", [bad], roots: ["/Work"]), bad)
        }
        XCTAssertThrowsError(try paths("\u{0}nothing", ["txt"], roots: ["/Work"]), "never becomes a types-only search")
    }

    func testDynamicWrapperChecksTheLayoutVersion() throws {
        let dylibPath = FinderCoreFFI.defaultLibraryPath()
        guard FileManager.default.fileExists(atPath: dylibPath) else {
            throw XCTSkip("finder-core dylib not found at \(dylibPath). Build the Rust library first.")
        }
        // The matching library loads; a library without the version symbol is refused before any
        // struct-based call (libSystem stands in for an older finder-core).
        XCTAssertNoThrow(try FinderCoreFFI(libraryPath: dylibPath))
        XCTAssertNoThrow(try FinderCoreDynamicLibrary.validateLayout(FinderCore.abiVersion))
        XCTAssertThrowsError(try FinderCoreDynamicLibrary.validateLayout(FinderCore.abiVersion + 1)) { error in
            guard case FinderCoreError.abiMismatch = error else { return XCTFail("unexpected error \(error)") }
        }
        XCTAssertThrowsError(try FinderCoreFFI(libraryPath: "/usr/lib/libSystem.B.dylib")) { error in
            guard case FinderCoreError.symbolMissing("fc_abi_version") = error else {
                return XCTFail("unexpected error \(error)")
            }
        }
    }
}

final class LastOpenedTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func bytes(seconds: Int64, nanoseconds: Int64) -> [UInt8] {
        func le(_ value: Int64) -> [UInt8] { (0..<8).map { UInt8(truncatingIfNeeded: UInt64(bitPattern: value) >> (8 * $0)) } }
        return le(seconds) + le(nanoseconds)
    }

    func testDecodesLittleEndianTimespec() {
        // 2026-03-28 18:06:52 UTC + 0.5 s, laid out as the attribute stores it.
        let fixture: [UInt8] = [0x8c, 0x18, 0xc8, 0x69, 0x00, 0x00, 0x00, 0x00,
                                0x00, 0x65, 0xcd, 0x1d, 0x00, 0x00, 0x00, 0x00]
        XCTAssertEqual(LastOpened.decode(fixture, now: now), 1_774_721_164)
        XCTAssertEqual(LastOpened.decode(bytes(seconds: 1_700_000_000, nanoseconds: 0), now: now), 1_700_000_000)
    }

    func testRejectsMalformedValues() {
        XCTAssertNil(LastOpened.decode(bytes(seconds: 1_700_000_000, nanoseconds: 1_000_000_000), now: now))
        XCTAssertNil(LastOpened.decode(bytes(seconds: 1_700_000_000, nanoseconds: -1), now: now))
        XCTAssertNil(LastOpened.decode(bytes(seconds: 100, nanoseconds: 0), now: now), "before 1984")
        XCTAssertNil(LastOpened.decode(bytes(seconds: 1_800_000_000 + 86_401, nanoseconds: 0), now: now), "future")
        XCTAssertNil(LastOpened.decode(Array(bytes(seconds: 1_700_000_000, nanoseconds: 0).prefix(15)), now: now))
    }

    func testReadsTheAttributeFromASyntheticFile() throws {
        // realpath, because the temporary folder sits under /var, itself a symlink, and no link in
        // the path is followed (resolvingSymlinksInPath would map /private/var back to /var).
        let temp = try XCTUnwrap(realpath(FileManager.default.temporaryDirectory.path, nil))
        defer { free(temp) }
        let directory = URL(fileURLWithPath: String(cString: temp)).appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("note.txt")
        try "synthetic".write(to: file, atomically: true, encoding: .utf8)
        XCTAssertNil(LastOpened.seconds(atPath: file.path), "no attribute")

        func set(_ value: [UInt8], on path: String) {
            let status = value.withUnsafeBytes { raw in
                setxattr(path, LastOpened.attributeName, raw.baseAddress, raw.count, 0, XATTR_NOFOLLOW)
            }
            XCTAssertEqual(status, 0)
        }
        set(bytes(seconds: 1_700_000_000, nanoseconds: 42), on: file.path)
        XCTAssertEqual(LastOpened.seconds(atPath: file.path), 1_700_000_000)
        set(bytes(seconds: 1_700_000_000, nanoseconds: 42) + [0], on: file.path)
        XCTAssertNil(LastOpened.seconds(atPath: file.path), "17 bytes")

        // A symlink's own attributes are read, never its target's.
        set(bytes(seconds: 1_700_000_000, nanoseconds: 0), on: file.path)
        let link = directory.appendingPathComponent("link.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertNil(LastOpened.seconds(atPath: link.path))
        XCTAssertNil(LastOpened.seconds(atPath: file.path + "\u{0}x"))

        // Nor through a symlinked parent folder.
        let linkedFolder = directory.appendingPathComponent("linked")
        try FileManager.default.createSymbolicLink(at: linkedFolder, withDestinationURL: directory)
        XCTAssertNil(LastOpened.seconds(atPath: linkedFolder.appendingPathComponent("note.txt").path))
        XCTAssertEqual(LastOpened.seconds(atPath: file.path), 1_700_000_000)
    }

    func testSortsInsideRootsOnly() {
        let hits = ["/W/a", "/W/b", "/W/c", "/WX/d", "/W/e"].map {
            FinderCore.Hit(path: $0, name: $0, mtime: 0, size: 0, score: 1)
        }
        let dates: [String: Int64] = ["/W/a": 10, "/W/b": 30, "/W/c": 10, "/WX/d": 99]
        var read: [String] = []
        let sorted = LastOpened.sorted(hits, roots: ["/W/"], limit: 4, read: { path in
            read.append(path)
            return dates[path]
        })
        XCTAssertEqual(sorted.map(\.path), ["/W/b", "/W/a", "/W/c", "/WX/d"], "ties keep order; unknown last")
        XCTAssertEqual(sorted.map(\.lastOpened), [30, 10, 10, nil])
        XCTAssertFalse(read.contains("/WX/d"), "outside every root: never read")
        let escaping = [FinderCore.Hit(path: "/W/../etc/x", name: "x", mtime: 0, size: 0, score: 1),
                        FinderCore.Hit(path: "/W/./y", name: "y", mtime: 0, size: 0, score: 1)]
        XCTAssertEqual(LastOpened.sorted(escaping, roots: ["/W"], limit: 5, read: { _ in 1 }).compactMap(\.lastOpened), [])

        XCTAssertEqual(LastOpened.sorted(hits, roots: [], limit: 5, read: { _ in 1 }).compactMap(\.lastOpened), [])
        // Empty or relative roots are ignored rather than widening to everything.
        XCTAssertEqual(LastOpened.sorted(hits, roots: ["", "W"], limit: 5, read: { _ in 1 }).compactMap(\.lastOpened), [])
        let oldestFirst = LastOpened.sorted(hits, roots: ["/W"], limit: 5, ascending: true, read: { dates[$0] })
        XCTAssertEqual(oldestFirst.map(\.path), ["/W/a", "/W/c", "/W/b", "/WX/d", "/W/e"])
        XCTAssertEqual(LastOpened.sorted(hits, roots: ["/"], limit: 5, read: { _ in 1 }).compactMap(\.lastOpened).count, 5)
        XCTAssertEqual(LastOpened.sorted(hits, roots: ["/W"], limit: 5, isCancelled: { true }, read: { _ in 1 }), [])
    }
}
