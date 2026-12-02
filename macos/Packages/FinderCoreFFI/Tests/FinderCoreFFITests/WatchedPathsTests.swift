import XCTest
@testable import FinderCoreFFI

final class WatchedPathsTests: XCTestCase {
    func testResolvedEventPathMapsOntoTheListedFolder() {
        let paths = WatchedPaths(roots: [.init(listed: "/var/folders/Work", resolved: "/private/var/folders/Work")])
        XCTAssertEqual(
            paths.map(eventPath: "/private/var/folders/Work/a/b.txt"),
            .init(root: "/var/folders/Work", path: "/var/folders/Work/a/b.txt"))
        XCTAssertEqual(
            paths.map(eventPath: "/var/folders/Work/b.txt"),
            .init(root: "/var/folders/Work", path: "/var/folders/Work/b.txt"))
        XCTAssertEqual(
            paths.map(eventPath: "/private/var/folders/Work/"),
            .init(root: "/var/folders/Work", path: "/var/folders/Work"))
    }

    func testWholeComponentsOnlyAndDeepestFolderWins() {
        let paths = WatchedPaths(roots: [
            .init(listed: "/Users/u/Work", resolved: "/Users/u/Work"),
            .init(listed: "/Users/u/Work/Clients", resolved: "/Users/u/Work/Clients"),
        ])
        XCTAssertNil(paths.map(eventPath: "/Users/u/WorkArchive/a.txt"))
        XCTAssertNil(paths.map(eventPath: "/Users/u/Wor"))
        XCTAssertEqual(paths.map(eventPath: "/Users/u/Work/Clients/x.pdf")?.root, "/Users/u/Work/Clients")
        XCTAssertEqual(paths.map(eventPath: "/Users/u/Work/x.pdf")?.root, "/Users/u/Work")
        XCTAssertEqual(paths.folders(inside: "/Users/u"), ["/Users/u/Work", "/Users/u/Work/Clients"])
        XCTAssertEqual(paths.folders(inside: "/Users/u/Work/Clients"), ["/Users/u/Work/Clients"])
        XCTAssertEqual(paths.folders(inside: "/Users/u/Wor"), [])
    }

    func testCanonicallyEquivalentSpellingsStayDistinct() {
        let composed = "/Users/u/Caf\u{E9}"
        let decomposed = "/Users/u/Cafe\u{301}"
        // Two saved folders whose names differ only in normalization: each event goes to its own.
        let both = WatchedPaths(roots: [
            .init(listed: composed, resolved: composed), .init(listed: decomposed, resolved: decomposed),
        ])
        XCTAssertEqual(both.map(eventPath: composed + "/a.txt")?.root, composed)
        XCTAssertEqual(both.map(eventPath: decomposed + "/a.txt")?.root, decomposed)

        // One saved folder: an event spelling the folder differently still maps onto it, and the
        // name below the folder keeps its own spelling.
        let one = WatchedPaths(roots: [.init(listed: composed, resolved: composed)])
        let mapped = one.map(eventPath: decomposed + "/Cafe\u{301}.txt")
        XCTAssertEqual(mapped?.root, composed)
        XCTAssertEqual(mapped.map { Array($0.path.utf8) }, Array((composed + "/Cafe\u{301}.txt").utf8))
    }

    func testDeepestFolderWinsAcrossSpellings() {
        let outer = "/W"
        let inner = "/W/.Caf\u{E9}"
        let paths = WatchedPaths(roots: [
            .init(listed: outer, resolved: outer), .init(listed: inner, resolved: inner),
        ])
        // The event spells the inner folder decomposed: it still belongs to the inner folder.
        let mapped = paths.map(eventPath: "/W/.Cafe\u{301}/notes.txt")
        XCTAssertEqual(mapped.map { Array($0.root.utf8) }, Array(inner.utf8))
        XCTAssertEqual(mapped.map { Array($0.path.utf8) }, Array((inner + "/notes.txt").utf8))
    }

    func testEveryOverlappingFolderGetsTheEvent() {
        let paths = WatchedPaths(roots: [
            .init(listed: "/var/W", resolved: "/private/var/W"),
            .init(listed: "/private/var/W/Sub", resolved: "/private/var/W/Sub"),
        ])
        XCTAssertEqual(paths.mapAll(eventPath: "/private/var/W/Sub/report.txt"), [
            .init(root: "/private/var/W/Sub", path: "/private/var/W/Sub/report.txt"),
            .init(root: "/var/W", path: "/var/W/Sub/report.txt"),
        ])
        XCTAssertEqual(paths.mapAll(eventPath: "/private/var/W/top.txt").map(\.root), ["/var/W"])
    }

    func testHiddenComponentsBelowTheFolder() {
        // Hidden components above the saved folder do not count.
        XCTAssertFalse(WatchedPaths.isHidden(path: "/Users/u/.hidden/Work/a.txt", under: "/Users/u/.hidden/Work"))
        XCTAssertTrue(WatchedPaths.isHidden(path: "/Users/u/Work/.git/config", under: "/Users/u/Work"))
        XCTAssertTrue(WatchedPaths.isHidden(path: "/Users/u/Work/a/.DS_Store", under: "/Users/u/Work"))
        XCTAssertFalse(WatchedPaths.isHidden(path: "/Users/u/Work/a/b.txt", under: "/Users/u/Work"))
        XCTAssertFalse(WatchedPaths.isHidden(path: "/Users/u/Work", under: "/Users/u/Work"))
        XCTAssertFalse(WatchedPaths.isHidden(path: "/Users/u/Other/.x", under: "/Users/u/Work"))
    }
}
