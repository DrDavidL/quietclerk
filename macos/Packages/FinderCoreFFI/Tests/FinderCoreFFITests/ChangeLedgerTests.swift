import XCTest
@testable import FinderCoreFFI

final class ChangeLedgerTests: XCTestCase {
    func testCompletedPassClearsOnlyWhatItTook() throws {
        var ledger = ChangeLedger()
        ledger.record("/W/a.txt", kind: .file)
        let ticket = try XCTUnwrap(ledger.take())
        XCTAssertEqual(ticket.files, ["/W/a.txt"])
        // Changed again while the pass ran, and a new file appeared.
        ledger.record("/W/a.txt", kind: .file)
        ledger.record("/W/b.txt", kind: .file)
        ledger.complete(ticket)
        XCTAssertEqual(ledger.take()?.files, ["/W/a.txt", "/W/b.txt"])
    }

    func testPassThatNeverCompletesLosesNothing() throws {
        var ledger = ChangeLedger()
        ledger.record("/W/a.txt", kind: .file)
        ledger.record("/W/Sub", kind: .tree)
        let cancelled = try XCTUnwrap(ledger.take())
        // A superseding pass takes the same work and completes.
        let next = try XCTUnwrap(ledger.take())
        XCTAssertEqual(next, cancelled)
        ledger.complete(next)
        XCTAssertTrue(ledger.isEmpty)
    }

    func testTreesCoverWhatIsInsideThem() throws {
        var ledger = ChangeLedger()
        ledger.record("/W/Sub/a.txt", kind: .file)
        ledger.record("/W/Sub", kind: .tree)
        ledger.record("/W/Sub/Deeper", kind: .tree)
        ledger.record("/W/SubOther/b.txt", kind: .file)
        ledger.record("/W/Sub", kind: .file)  // never downgrades the tree
        let ticket = try XCTUnwrap(ledger.take())
        XCTAssertEqual(ticket.trees, ["/W/Sub"])
        XCTAssertEqual(ticket.files, ["/W/SubOther/b.txt"])
        ledger.complete(ticket)
        XCTAssertTrue(ledger.isEmpty, "covered entries leave with their tree")
    }

    func testChangeInsideATreeInFlightSurvivesItsCompletion() throws {
        var ledger = ChangeLedger()
        ledger.record("/W/Sub", kind: .tree)
        let ticket = try XCTUnwrap(ledger.take())
        ledger.record("/W/Sub/new.txt", kind: .file)
        ledger.complete(ticket)
        XCTAssertEqual(ledger.take()?.files, ["/W/Sub/new.txt"])
    }

    func testCompleteFullRunRetiresWhatItCovered() throws {
        var ledger = ChangeLedger()
        ledger.record("/W/Huge", kind: .tree)  // too big for a targeted pass
        ledger.recordRescanAll()
        let started = ledger.sequence
        ledger.record("/W/later.txt", kind: .file)  // arrives while the full run lists
        ledger.fullRunCompleted(startedAt: started)
        let left = try XCTUnwrap(ledger.take())
        XCTAssertEqual(left.files, ["/W/later.txt"])
        XCTAssertEqual(left.trees, [])
        XCTAssertFalse(left.rescanOwed)
    }

    func testRemovedParentTreeIsProjectedOntoSavedSubfolders() throws {
        var ledger = ChangeLedger()
        ledger.record("/W", kind: .tree)  // /W itself is no longer saved; /W/A and /W/B are
        ledger.record("/W/gone.txt", kind: .file)
        ledger.retain(
            where: { $0.hasPrefix("/W/A") || $0.hasPrefix("/W/B") },
            covered: { $0 == "/W" ? ["/W/A", "/W/B"] : [] })
        let ticket = try XCTUnwrap(ledger.take())
        XCTAssertEqual(ticket.trees, ["/W/A", "/W/B"])
        XCTAssertEqual(ticket.files, [])
    }

    func testRetainDropsWorkOutsideSavedFolders() throws {
        var ledger = ChangeLedger()
        ledger.record("/W/Removed/a.txt", kind: .file)
        ledger.record("/W/Kept/b.txt", kind: .file)
        ledger.retain { $0.hasPrefix("/W/Kept/") }
        XCTAssertEqual(ledger.take()?.files, ["/W/Kept/b.txt"])
    }

    func testCanonicallyEquivalentSpellingsStayDistinct() throws {
        var ledger = ChangeLedger()
        ledger.record("/W/Caf\u{E9}.txt", kind: .file)
        ledger.record("/W/Cafe\u{301}.txt", kind: .file)
        XCTAssertEqual(try XCTUnwrap(ledger.take()).files.count, 2)
    }

    func testOwedRescanClearsOnlyAfterAFullRunThatStartedLater() throws {
        var ledger = ChangeLedger()
        ledger.recordRescanAll()
        let started = ledger.sequence
        XCTAssertEqual(ledger.take()?.rescanOwed, true)
        // A targeted pass does not satisfy it.
        ledger.complete(try XCTUnwrap(ledger.take()))
        XCTAssertFalse(ledger.isEmpty)
        // A loss after the full run started keeps it owed.
        ledger.recordRescanAll()
        ledger.fullRunCompleted(startedAt: started)
        XCTAssertEqual(ledger.take()?.rescanOwed, true)
        ledger.fullRunCompleted(startedAt: ledger.sequence)
        XCTAssertTrue(ledger.isEmpty)
    }
}
