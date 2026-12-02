import Darwin
import Foundation
import XCTest

@testable import DocumentText

final class ResidencyCacheTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_000_000)

    func testRemembersAnswerWithinLifetime() {
        var cache = ResidencyCache(lifetime: 30)
        var checks = 0
        let check: (String) -> FileReader.Residency = { _ in
            checks += 1
            return .dataless
        }
        XCTAssertEqual(cache.residency(of: "/a", now: start, check: check), .dataless)
        XCTAssertEqual(cache.residency(of: "/a", now: start.addingTimeInterval(29), check: check), .dataless)
        XCTAssertEqual(checks, 1)
    }

    func testChecksAgainOnceExpired() {
        var cache = ResidencyCache(lifetime: 30)
        _ = cache.residency(of: "/a", now: start) { _ in .dataless }
        XCTAssertEqual(cache.residency(of: "/a", now: start.addingTimeInterval(30)) { _ in .resident }, .resident)
        // A clock that went backwards does not keep an answer alive either.
        XCTAssertEqual(cache.residency(of: "/a", now: start.addingTimeInterval(-1)) { _ in .unknown }, .unknown)
    }

    func testPathsAreIndependentAndUnknownIsRemembered() {
        var cache = ResidencyCache(lifetime: 30)
        _ = cache.residency(of: "/a", now: start) { _ in .resident }
        _ = cache.residency(of: "/b", now: start) { _ in .unknown }
        XCTAssertEqual(cache.residency(of: "/a", now: start) { _ in .dataless }, .resident)
        XCTAssertEqual(cache.residency(of: "/b", now: start) { _ in .dataless }, .unknown)
    }

    func testStoreReplacesAnswerAndRemoveAllForgets() {
        var cache = ResidencyCache(lifetime: 30)
        _ = cache.residency(of: "/a", now: start) { _ in .dataless }
        cache.store(.resident, for: "/a", now: start.addingTimeInterval(1))
        XCTAssertEqual(cache.residency(of: "/a", now: start.addingTimeInterval(2)) { _ in .dataless }, .resident)
        cache.removeAll()
        XCTAssertEqual(cache.count, 0)
        XCTAssertEqual(cache.residency(of: "/a", now: start.addingTimeInterval(2)) { _ in .dataless }, .dataless)
    }

    func testCapacityDropsExpiredAnswersFirstThenEverything() {
        var cache = ResidencyCache(lifetime: 30, capacity: 3)
        cache.store(.resident, for: "/old", now: start)
        cache.store(.resident, for: "/b", now: start.addingTimeInterval(20))
        cache.store(.resident, for: "/c", now: start.addingTimeInterval(20))
        // Full: the expired answer makes room.
        cache.store(.dataless, for: "/d", now: start.addingTimeInterval(40))
        XCTAssertEqual(cache.count, 3)
        XCTAssertEqual(cache.residency(of: "/b", now: start.addingTimeInterval(40)) { _ in .unknown }, .resident)
        // Full of fresh answers: everything is dropped rather than growing.
        cache.store(.dataless, for: "/e", now: start.addingTimeInterval(41))
        XCTAssertEqual(cache.count, 1)
        // Replacing a remembered path never evicts anything.
        cache.store(.resident, for: "/e", now: start.addingTimeInterval(42))
        XCTAssertEqual(cache.count, 1)
    }

    func testStampReportsDatalessFlag() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try Data([1]).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertEqual(FileStamp.of(path: url.path)?.isDataless, false)

        // SF_DATALESS is set only by the kernel for File Provider placeholders, so the flag is
        // checked on a constructed stat.
        var info = stat()
        info.st_mode = S_IFREG | 0o644
        info.st_flags = UInt32(SF_DATALESS)
        let stamp = FileStamp(info)
        XCTAssertTrue(stamp.isDataless)
        XCTAssertTrue(stamp.isRegularFile)
    }
}
