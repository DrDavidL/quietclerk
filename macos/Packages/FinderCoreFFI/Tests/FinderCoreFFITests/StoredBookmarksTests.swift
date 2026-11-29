import XCTest
@testable import FinderCoreFFI

final class StoredBookmarksTests: XCTestCase {
    private let a = Data([1, 2, 3])
    private let b = Data([4, 5, 6])

    func testReadsElementsAndRejectsNonArrays() {
        guard case .missing = StoredBookmarks.contents(of: nil) else { return XCTFail() }
        guard case .unreadable = StoredBookmarks.contents(of: "not a list") else { return XCTFail() }
        guard case .elements(let elements) = StoredBookmarks.contents(of: [a, "junk", b] as [Any]) else {
            return XCTFail()
        }
        XCTAssertEqual(StoredBookmarks.entries(in: elements).map(\.data), [a, b])
    }

    func testIdentityIgnoresPositionAndCollapsesDuplicates() {
        let elements: [Any] = [a, b, a]
        let entries = StoredBookmarks.entries(in: elements)
        XCTAssertEqual(entries.map(\.data), [a, b])
        XCTAssertEqual(entries[0].id, StoredBookmarks.id(for: a))
        XCTAssertNotEqual(entries[0].id, entries[1].id)
    }

    func testRemoveKeepsEverythingElse() {
        // An unreadable element ahead of the target must not shift which folder is removed.
        let elements: [Any] = ["junk", a, 42, b, a]
        let remaining = StoredBookmarks.removing(id: StoredBookmarks.id(for: a), from: elements)
        XCTAssertEqual(remaining.count, 3)
        XCTAssertEqual(remaining[0] as? String, "junk")
        XCTAssertEqual(remaining[1] as? Int, 42)
        XCTAssertEqual(remaining[2] as? Data, b)
    }

    func testAppendKeepsMixedElementsAndSkipsDuplicates() {
        let elements: [Any] = ["junk", a]
        let added = StoredBookmarks.appending(b, to: elements)
        XCTAssertEqual(added.count, 3)
        XCTAssertEqual(added[0] as? String, "junk")
        XCTAssertEqual(StoredBookmarks.appending(a, to: elements).count, 2)
    }

    func testDisabledIDsReadElementByElement() {
        XCTAssertEqual(StoredBookmarks.disabledIDs(from: ["x", 3, "y"] as [Any]), ["x", "y"])
        XCTAssertEqual(StoredBookmarks.disabledIDs(from: "x"), [])
        XCTAssertEqual(StoredBookmarks.disabledIDs(from: nil), [])
    }
}
