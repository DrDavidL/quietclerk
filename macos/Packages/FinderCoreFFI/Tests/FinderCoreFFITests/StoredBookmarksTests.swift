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

    func testReconnectReplacesInPlaceAndCarriesTheSwitch() {
        let c = Data([7])
        let (oldID, newID, otherID) = (StoredBookmarks.id(for: a), StoredBookmarks.id(for: c), StoredBookmarks.id(for: b))
        let elements: [Any] = ["junk", a, b, a]

        let off = StoredBookmarks.reconnecting(
            id: oldID, with: c, alreadySaved: false, elements: elements, disabled: [oldID, otherID])
        XCTAssertEqual(off.elements.count, 3, "the second copy goes")
        XCTAssertEqual(off.elements[0] as? String, "junk")
        XCTAssertEqual(off.elements[1] as? Data, c)
        XCTAssertEqual(off.elements[2] as? Data, b)
        XCTAssertEqual(off.disabled, [newID, otherID])

        let on = StoredBookmarks.reconnecting(id: oldID, with: c, alreadySaved: false, elements: elements, disabled: [])
        XCTAssertEqual(on.disabled, [])
    }

    func testReconnectToASavedFolderOnlyDropsTheBrokenEntry() {
        let (oldID, otherID) = (StoredBookmarks.id(for: a), StoredBookmarks.id(for: b))
        // The same folder saved under other data, then under the very same data.
        for (data, alreadySaved) in [(Data([7]), true), (b, false)] {
            let result = StoredBookmarks.reconnecting(
                id: oldID, with: data, alreadySaved: alreadySaved, elements: [a, b], disabled: [oldID])
            XCTAssertEqual(result.elements.count, 1)
            XCTAssertEqual(result.elements.first as? Data, b)
            XCTAssertEqual(result.disabled, [], "the saved folder keeps its own setting")
        }
        let kept = StoredBookmarks.reconnecting(
            id: oldID, with: b, alreadySaved: true, elements: [a, b], disabled: [otherID])
        XCTAssertEqual(kept.disabled, [otherID])
    }

    func testUnavailableReasonAndLogSummary() {
        func error(_ domain: String, _ code: Int, under: NSError? = nil) -> NSError {
            var info: [String: Any] = [NSFilePathErrorKey: "/Users/someone/Secret", NSLocalizedDescriptionKey: "Secret"]
            info[NSUnderlyingErrorKey] = under
            return NSError(domain: domain, code: code, userInfo: info)
        }
        let missing = error(NSPOSIXErrorDomain, Int(ENOENT))
        for found in [error(NSCocoaErrorDomain, 4), error(NSCocoaErrorDomain, 260), missing,
                      error(NSCocoaErrorDomain, 256, under: missing)] {
            XCTAssertEqual(StoredBookmarks.UnavailableReason(found), .notFound, "\(found)")
        }
        // The same numbers in another domain mean something else.
        for other in [error(NSCocoaErrorDomain, 259), error(NSCocoaErrorDomain, 257), error(NSOSStatusErrorDomain, 4)] {
            XCTAssertEqual(StoredBookmarks.UnavailableReason(other), .permissionUnusable, "\(other)")
        }
        XCTAssertEqual(
            StoredBookmarks.logSummary(error(NSCocoaErrorDomain, 256, under: missing)),
            "NSCocoaErrorDomain 256 < NSPOSIXErrorDomain 2", "no path or message")
    }

    func testDisabledIDsReadElementByElement() {
        XCTAssertEqual(StoredBookmarks.disabledIDs(from: ["x", 3, "y"] as [Any]), ["x", "y"])
        XCTAssertEqual(StoredBookmarks.disabledIDs(from: "x"), [])
        XCTAssertEqual(StoredBookmarks.disabledIDs(from: nil), [])
    }
}
