import Foundation
import XCTest

@testable import FinderCoreFFI

final class RetryLedgerTests: XCTestCase {
    private var url: URL!

    override func setUp() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("ledger-\(UUID().uuidString)/Retry.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func testAddIsSavedImmediately() throws {
        let ledger = RetryLedger(fileURL: url)
        try ledger.add("/Work/a.pdf")
        XCTAssertEqual(RetryLedger(fileURL: url).paths, ["/Work/a.pdf"])
    }

    func testRemovalWaitsForCommit() throws {
        let ledger = RetryLedger(fileURL: url)
        try ledger.add("/Work/a.pdf")
        try ledger.add("/Work/b.pdf")

        ledger.markResolved("/Work/a.pdf")
        // Not committed yet: a restart still sees the entry.
        XCTAssertEqual(RetryLedger(fileURL: url).paths, ["/Work/a.pdf", "/Work/b.pdf"])

        // A failed commit keeps it for the next pass.
        ledger.discardPendingResolutions()
        try ledger.commitResolved()
        XCTAssertEqual(RetryLedger(fileURL: url).paths, ["/Work/a.pdf", "/Work/b.pdf"])

        ledger.markResolved("/Work/a.pdf")
        try ledger.commitResolved()
        XCTAssertEqual(RetryLedger(fileURL: url).paths, ["/Work/b.pdf"])
    }

    func testReAddingCancelsAPendingResolution() throws {
        let ledger = RetryLedger(fileURL: url)
        try ledger.add("/Work/a.pdf")
        ledger.markResolved("/Work/a.pdf")
        try ledger.add("/Work/a.pdf")
        try ledger.commitResolved()
        XCTAssertTrue(ledger.contains("/Work/a.pdf"))
    }

    func testAddFailsWhenItCannotSave() throws {
        let ledger = RetryLedger(fileURL: url)
        XCTAssertFalse(ledger.loadFailed)
        // Obstruct the file after loading: a directory where the file should be fails the write.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        XCTAssertThrowsError(try ledger.add("/Work/a.pdf"))
        XCTAssertFalse(ledger.contains("/Work/a.pdf"), "a failed save leaves nothing in memory")

        try FileManager.default.removeItem(at: url)
        try ledger.add("/Work/b.pdf")
        XCTAssertEqual(RetryLedger(fileURL: url).paths, ["/Work/b.pdf"])
    }

    func testRemoveAll() throws {
        let ledger = RetryLedger(fileURL: url)
        try ledger.add("/Work/a.pdf")
        try ledger.removeAll()
        XCTAssertTrue(RetryLedger(fileURL: url).paths.isEmpty)
    }

    func testUnreadableLedgerIsNeverOverwritten() throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("not json".utf8).write(to: url)
        let ledger = RetryLedger(fileURL: url)
        XCTAssertTrue(ledger.loadFailed)
        XCTAssertThrowsError(try ledger.add("/Work/a.pdf"))
        XCTAssertEqual(try Data(contentsOf: url), Data("not json".utf8), "file left untouched")
        try ledger.removeAll()
        XCTAssertFalse(ledger.loadFailed)
        try ledger.add("/Work/a.pdf")
        XCTAssertEqual(RetryLedger(fileURL: url).paths, ["/Work/a.pdf"])
    }
}

final class QuarantineTests: XCTestCase {
    private var url: URL!

    override func setUp() {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("quarantine-\(UUID().uuidString)/Quarantine.json")
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    func testMatchesOnlyTheSameFileVersion() throws {
        let quarantine = Quarantine(fileURL: url, extractionVersion: 2)
        try quarantine.add(path: "/Work/bad.pdf", mtime: 10, size: 99)
        let reloaded = Quarantine(fileURL: url, extractionVersion: 2)
        XCTAssertTrue(reloaded.isQuarantined(path: "/Work/bad.pdf", mtime: 10, size: 99))
        XCTAssertFalse(reloaded.isQuarantined(path: "/Work/bad.pdf", mtime: 11, size: 99))
        XCTAssertFalse(reloaded.isQuarantined(path: "/Work/bad.pdf", mtime: 10, size: 100))
        XCTAssertFalse(reloaded.isQuarantined(path: "/Work/other.pdf", mtime: 10, size: 99))
    }

    func testLegacyEntriesWithoutChangeTokenAreDroppedNotUnreadable() throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let legacy = #"[{"path":"/Work/old.pdf","mtime":1,"size":2,"extractionVersion":2}]"#
        try Data(legacy.utf8).write(to: url)
        let upgraded = Quarantine(fileURL: url, extractionVersion: 3)
        XCTAssertFalse(upgraded.loadFailed)
        XCTAssertEqual(upgraded.count, 0)
        try upgraded.add(path: "/Work/new.pdf", mtime: 1, size: 1, changeToken: 5)
        XCTAssertEqual(Quarantine(fileURL: url, extractionVersion: 3).count, 1)
    }

    func testChangeTokenDistinguishesSameSecondEdits() throws {
        let quarantine = Quarantine(fileURL: url, extractionVersion: 3)
        try quarantine.add(path: "/Work/bad.pdf", mtime: 10, size: 99, changeToken: 111)
        XCTAssertTrue(quarantine.isQuarantined(path: "/Work/bad.pdf", mtime: 10, size: 99, changeToken: 111))
        XCTAssertFalse(quarantine.isQuarantined(path: "/Work/bad.pdf", mtime: 10, size: 99, changeToken: 112))
    }

    func testNewExtractorVersionDropsOldEntries() throws {
        try Quarantine(fileURL: url, extractionVersion: 2).add(path: "/Work/bad.pdf", mtime: 1, size: 1)
        let upgraded = Quarantine(fileURL: url, extractionVersion: 3)
        XCTAssertEqual(upgraded.count, 0)
        XCTAssertEqual(Quarantine(fileURL: url, extractionVersion: 2).count, 0, "old entries were removed on disk")
    }

    func testRemove() throws {
        let quarantine = Quarantine(fileURL: url, extractionVersion: 2)
        try quarantine.add(path: "/a.pdf", mtime: 1, size: 1)
        try quarantine.add(path: "/b.pdf", mtime: 1, size: 1)
        try quarantine.add(path: "/c.pdf", mtime: 1, size: 1)
        try quarantine.remove(path: "/a.pdf")
        try quarantine.remove(paths: ["/b.pdf"])
        XCTAssertEqual(Quarantine(fileURL: url, extractionVersion: 2).entries.keys.sorted(), ["/c.pdf"])
    }

    func testUnreadableQuarantineIsNeverOverwritten() throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("garbage".utf8).write(to: url)
        let quarantine = Quarantine(fileURL: url, extractionVersion: 2)
        XCTAssertTrue(quarantine.loadFailed)
        XCTAssertThrowsError(try quarantine.add(path: "/a.pdf", mtime: 1, size: 1))
        XCTAssertThrowsError(try quarantine.remove(path: "/a.pdf"), "no silent success on an unreadable file")
        XCTAssertThrowsError(try quarantine.remove(paths: ["/a.pdf"]))
        XCTAssertEqual(try Data(contentsOf: url), Data("garbage".utf8))
        try quarantine.reset()
        XCTAssertFalse(quarantine.loadFailed)
        try quarantine.add(path: "/a.pdf", mtime: 1, size: 1)
        XCTAssertEqual(Quarantine(fileURL: url, extractionVersion: 2).count, 1)
    }

    func testFailedSaveKeepsEntriesInMemory() throws {
        let quarantine = Quarantine(fileURL: url, extractionVersion: 2)
        try quarantine.add(path: "/a.pdf", mtime: 1, size: 1)
        // Replace the file with a directory so the next save fails.
        try FileManager.default.removeItem(at: url)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        XCTAssertThrowsError(try quarantine.remove(path: "/a.pdf"))
        XCTAssertTrue(quarantine.isQuarantined(path: "/a.pdf", mtime: 1, size: 1))
        XCTAssertThrowsError(try quarantine.add(path: "/b.pdf", mtime: 1, size: 1))
        XCTAssertEqual(quarantine.count, 1)
        // A failed reset of a readable quarantine does not mark it unreadable.
        XCTAssertThrowsError(try quarantine.reset())
        XCTAssertFalse(quarantine.loadFailed)
        try FileManager.default.removeItem(at: url)
        try quarantine.add(path: "/b.pdf", mtime: 1, size: 1)
        XCTAssertEqual(quarantine.count, 2)
    }
}

final class IndexRunSummaryTests: XCTestCase {
    private func complete() -> IndexRunSummary {
        var summary = IndexRunSummary()
        summary.roots = [
            .init(path: "/Work", accessible: true, traversalComplete: true),
            .init(path: "/Home", accessible: true, traversalComplete: true),
        ]
        return summary
    }

    func testCompleteRun() {
        XCTAssertTrue(complete().isComplete)
        XCTAssertNil(complete().blockingRoot)
    }

    func testEachFailureKeepsTheBackfillOpen() {
        var noRoots = IndexRunSummary()
        noRoots.roots = []
        XCTAssertFalse(noRoots.isComplete)

        var inaccessible = complete()
        inaccessible.roots[1] = .init(path: "/Home", accessible: false, traversalComplete: false)
        XCTAssertFalse(inaccessible.isComplete)
        XCTAssertEqual(inaccessible.blockingRoot, "/Home")

        var partial = complete()
        partial.roots[0] = .init(path: "/Work", accessible: true, traversalComplete: false)
        XCTAssertFalse(partial.isComplete)

        for mutate: (inout IndexRunSummary) -> Void in [
            { $0.writeFailures = 1 }, { $0.commitFailures = 1 }, { $0.ledgerFailures = 1 }, { $0.readFailures = 1 },
            { $0.helperUnavailable = true }, { $0.cancelled = true },
        ] {
            var summary = complete()
            mutate(&summary)
            XCTAssertFalse(summary.isComplete)
        }
    }

    func testListedEverythingIgnoresOnlyRetriedReads() {
        XCTAssertTrue(complete().listedEverything)
        for mutate: (inout IndexRunSummary) -> Void in [{ $0.readFailures = 3 }, { $0.helperUnavailable = true }] {
            var summary = complete()
            mutate(&summary)
            XCTAssertTrue(summary.listedEverything, "unread files wait in the retry ledger")
        }
        for mutate: (inout IndexRunSummary) -> Void in [
            { $0.writeFailures = 1 }, { $0.commitFailures = 1 }, { $0.ledgerFailures = 1 }, { $0.cancelled = true },
            { $0.roots[0] = .init(path: "/Work", accessible: true, traversalComplete: false) },
            { $0.roots[1] = .init(path: "/Home", accessible: false, traversalComplete: false) },
        ] {
            var summary = complete()
            mutate(&summary)
            XCTAssertFalse(summary.listedEverything)
        }
    }
}

final class RootFilterSearchTests: XCTestCase {
    func testFolderFilterThroughTheSwiftWrapper() throws {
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

        func add(_ path: String, _ text: String) {
            let meta = FinderCore.FileMeta(
                path: path, name: (path as NSString).lastPathComponent, ext: "txt",
                modifiedAt: 1, size: 1, inode: 0, dev: 0)
            XCTAssertTrue(FinderCore.addOrUpdate(meta: meta, content: text))
        }
        for i in 0..<10 { add("/Archive/n\(i).txt", "invoice invoice invoice") }
        add("/Work/plan.txt", "invoice")
        add("/WorkArchive/x.txt", "invoice")
        XCTAssertTrue(FinderCore.commitAndRefresh())

        let filtered = try FinderCore.search("invoice", roots: ["/Work"], limit: 1).get()
        XCTAssertEqual(filtered.map(\.path), ["/Work/plan.txt"])
        XCTAssertEqual(try FinderCore.search("invoice", roots: [], limit: 50).get(), [])
        XCTAssertEqual(FinderCore.search("invoice", roots: ["/\u{0}Work"], limit: 50), .failure(.failed))
        XCTAssertEqual(try FinderCore.search("invoice", roots: nil, limit: 50).get().count, 12)

        // The change token crosses the FFI: same token skips, a new token replaces the content.
        let v1 = FinderCore.FileMeta(
            path: "/Work/token.txt", name: "token.txt", ext: "txt", modifiedAt: 9, size: 3, inode: 0, dev: 0,
            changeToken: 100)
        XCTAssertTrue(FinderCore.addOrUpdate(meta: v1, content: "oldtokenword"))
        XCTAssertTrue(FinderCore.commitAndRefresh())
        XCTAssertFalse(FinderCore.shouldReindex(meta: v1))
        let v2 = FinderCore.FileMeta(
            path: "/Work/token.txt", name: "token.txt", ext: "txt", modifiedAt: 9, size: 3, inode: 0, dev: 0,
            changeToken: 101)
        XCTAssertTrue(FinderCore.shouldReindex(meta: v2))
        XCTAssertTrue(FinderCore.addOrUpdate(meta: v2, content: "newtokenword"))
        XCTAssertTrue(FinderCore.commitAndRefresh())
        XCTAssertEqual(try FinderCore.search("newtokenword", roots: ["/Work"]).get().map(\.path), ["/Work/token.txt"])
        XCTAssertEqual(try FinderCore.search("oldtokenword", roots: ["/Work"]).get(), [])
        XCTAssertTrue(FinderCore.removePath("/Work/token.txt"))
        XCTAssertTrue(FinderCore.commitAndRefresh())

        // Listing and removing paths (used to drop files that no longer exist).
        XCTAssertEqual(FinderCore.indexedPaths(under: "/Work")?.sorted(), ["/Work/plan.txt"])
        XCTAssertTrue(FinderCore.removePath("/Work/plan.txt"))
        XCTAssertTrue(FinderCore.commitAndRefresh())
        XCTAssertEqual(FinderCore.indexedPaths(under: "/Work"), [])
        XCTAssertEqual(FinderCore.indexedPaths(under: "/WorkArchive"), ["/WorkArchive/x.txt"])
        XCTAssertNil(FinderCore.indexedPaths(under: "relative"))

        // Text after an embedded NUL is still indexed (Rust reads C strings up to the first NUL).
        let meta = FinderCore.FileMeta(
            path: "/Work/nul.txt", name: "nul.txt", ext: "txt", modifiedAt: 1, size: 1, inode: 0, dev: 0)
        XCTAssertTrue(FinderCore.addOrUpdate(meta: meta, content: "before\u{0}afterword"))
        XCTAssertTrue(FinderCore.commitAndRefresh())
        XCTAssertEqual(try FinderCore.search("afterword", roots: ["/Work"]).get().map(\.path), ["/Work/nul.txt"])

        FinderCore.close()
        XCTAssertEqual(FinderCore.search("invoice", roots: ["/Work"]), .failure(.failed))
    }
}
