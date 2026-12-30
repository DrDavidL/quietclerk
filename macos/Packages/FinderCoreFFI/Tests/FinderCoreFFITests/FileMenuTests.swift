import XCTest
@testable import FinderCoreFFI

final class FileMenuTests: XCTestCase {
    private func app(_ name: String, _ id: String?, _ path: String? = nil) -> FileMenu.App {
        FileMenu.App(url: URL(fileURLWithPath: path ?? "/Applications/\(name).app"), bundleID: id, name: name)
    }

    func testDefaultAppComesFirstAndCopiesCollapse() {
        let word = app("Word", "w"), pages = app("Pages", "p"), acorn = app("acorn", "a")
        let wordCopy = app("Word", "w", "/Users/x/Word.app")
        let given = [word, pages, wordCopy, acorn]
        XCTAssertEqual(FileMenu.openWithOrder(given, defaultApp: pages.url), [pages, acorn, word])
        // The copy that is the default wins over the one listed first.
        XCTAssertEqual(FileMenu.openWithOrder(given, defaultApp: wordCopy.url), [wordCopy, acorn, pages])
        XCTAssertEqual(FileMenu.openWithOrder(given, defaultApp: nil), [acorn, pages, word])
        XCTAssertEqual(FileMenu.openWithOrder([], defaultApp: word.url), [])
        // Apps without an identifier are told apart by where they are.
        XCTAssertEqual(FileMenu.openWithOrder([app("X", nil, "/1.app"), app("X", nil, "/2.app")], defaultApp: nil).count, 2)
    }

    func testNeighborAfterRemoval() {
        XCTAssertEqual(FileMenu.neighbor(of: "a", in: ["a", "b", "c"]), "b")
        XCTAssertEqual(FileMenu.neighbor(of: "c", in: ["a", "b", "c"]), "b")
        XCTAssertNil(FileMenu.neighbor(of: "a", in: ["a"]))
        XCTAssertNil(FileMenu.neighbor(of: "z", in: ["a"]))
        let composed = "/W/\u{E9}", decomposed = "/W/e\u{301}"
        XCTAssertEqual(composed, decomposed, "equal as text")
        XCTAssertEqual(FileMenu.neighbor(of: decomposed, in: [composed, decomposed, "/W/z"]), "/W/z")
    }
}
