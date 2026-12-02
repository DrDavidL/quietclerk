import XCTest
@testable import FinderCoreFFI

final class NamesFirstTests: XCTestCase {
    func testPendingNamesAndRollbackThroughTheSwiftWrapper() throws {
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

        func meta(_ path: String, token: UInt64 = 7) -> FinderCore.FileMeta {
            FinderCore.FileMeta(
                path: path, name: (path as NSString).lastPathComponent, ext: "txt",
                modifiedAt: 100, size: 5, inode: 0, dev: 0, changeToken: token)
        }

        XCTAssertTrue(FinderCore.addOrUpdate(meta: meta("/Work/indexed.txt"), content: "quarterly budget"))
        XCTAssertTrue(FinderCore.commitAndRefresh())

        // Only the absent file gets a pending name; the indexed one keeps its text.
        XCTAssertEqual(FinderCore.addNameIfAbsent(meta: meta("/Work/indexed.txt", token: 8)), false)
        XCTAssertEqual(FinderCore.addNameIfAbsent(meta: meta("/Work/minutes.txt")), true)
        XCTAssertTrue(FinderCore.commitAndRefresh())

        let byName = try FinderCore.search("minutes", roots: ["/Work"], limit: 10, sort: .relevance).get()
        XCTAssertEqual(byName.map(\.path), ["/Work/minutes.txt"])
        let byText = try FinderCore.search("budget", roots: ["/Work"], limit: 10, sort: .relevance).get()
        XCTAssertEqual(byText.map(\.path), ["/Work/indexed.txt"])
        XCTAssertTrue(FinderCore.shouldReindex(meta: meta("/Work/minutes.txt")), "a pending name always reindexes")

        // A rollback discards staged writes and keeps committed ones.
        XCTAssertTrue(FinderCore.addOrUpdate(meta: meta("/Work/staged.txt"), content: "staged"))
        XCTAssertTrue(FinderCore.removePath("/Work/indexed.txt"))
        XCTAssertTrue(FinderCore.rollback())
        XCTAssertTrue(FinderCore.commitAndRefresh())
        XCTAssertEqual(FinderCore.indexedPaths(under: "/Work")?.sorted(), ["/Work/indexed.txt", "/Work/minutes.txt"])
    }
}
