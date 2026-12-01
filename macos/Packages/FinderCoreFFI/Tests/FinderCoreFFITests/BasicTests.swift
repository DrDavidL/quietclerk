import XCTest
import Foundation
@testable import FinderCoreFFI

final class BasicTests: XCTestCase {
    func testInitSearch() throws {
        let dylibPath = FinderCoreFFI.defaultLibraryPath()
        guard FileManager.default.fileExists(atPath: dylibPath) else {
            throw XCTSkip("finder-core dylib not found at \(dylibPath). Build the Rust library first.")
        }

        // A fresh directory: an index left in the shared temp folder may use an older schema.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        XCTAssertTrue(FinderCore.initIndex(at: directory.path))
        let hits = FinderCore.search("README", scope: .name, limit: 5)
        XCTAssertNoThrow(try hits.get())
        FinderCore.close()
    }
}
