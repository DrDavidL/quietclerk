import XCTest
@testable import FinderCoreFFI

final class QuickFiltersTests: XCTestCase {
    func testQueryForTypesWordsAndBoth() {
        XCTAssertEqual(QuickFilter(name: "T", extensions: ["pdf", "docx"]).query, "ext:pdf OR ext:docx")
        XCTAssertEqual(QuickFilter(name: "W", words: "  budget 2026 ").query, "budget 2026")
        XCTAssertEqual(QuickFilter(name: "B", words: "budget", extensions: ["pdf"]).query, "(ext:pdf) budget")
        XCTAssertEqual(QuickFilter(name: "N", words: "-draft", extensions: ["pdf"]).query, "(ext:pdf) -draft")
        XCTAssertEqual(
            QuickFilter(name: "Q", words: "\"a OR b\" (c OR d)", extensions: ["pdf"]).query,
            "(ext:pdf) \"a OR b\" (c OR d)", "OR inside quotes or brackets is not top level")
        XCTAssertTrue(QuickFilters.hasTopLevelOr("(budget)OR(memo)"))
        XCTAssertTrue(QuickFilters.hasTopLevelOr(#""a\"b" OR memo"#), "an escaped quote doesn't end the phrase")
        XCTAssertFalse(QuickFilters.hasTopLevelOr(#""x \" OR y""#))
        XCTAssertFalse(QuickFilters.hasTopLevelOr("budget or memo"), "the operator is uppercase")
        XCTAssertEqual(
            QuickFilter(name: "B", words: "budget OR memo", extensions: ["pdf", "docx"]).query,
            "(ext:pdf OR ext:docx) AND (budget OR memo)")
        XCTAssertTrue(QuickFilter(name: "E", words: "   ").isEmpty)
    }

    func testAvailableExtensionsCoverEverythingOnce() {
        let mine = QuickFilter(name: "Mine", extensions: ["log", "pdf"])
        let all = QuickFilters.availableExtensions(filters: [mine] + QuickFilters.defaults(), ticked: ["zip", "docx"])
        XCTAssertEqual(all.first, "doc", "built-in order, whatever the order of the filters")
        XCTAssertEqual(Set(all).count, all.count)
        for type in ["pdf", "md", "heic", "swift", "log", "zip"] { XCTAssertTrue(all.contains(type), type) }
    }

    func testClickingAFilter() {
        let pdf = QuickFilter(name: "PDF", extensions: ["pdf"])
        // Types only: the words stay, and a second click unticks.
        let on = QuickFilters.applying(pdf, words: "budget", ticked: ["txt"], scope: .content)
        XCTAssertTrue(on == ("budget", ["pdf"], .content))
        XCTAssertTrue(QuickFilters.isActive(pdf, words: "budget", ticked: ["pdf"], scope: .content))
        let off = QuickFilters.applying(pdf, words: "budget", ticked: ["pdf"], scope: .content)
        XCTAssertTrue(off == ("budget", [], .content))

        // Words: the saved search replaces the box, types and scope, every time.
        let saved = QuickFilter(name: "S", words: " plan OR memo ", extensions: ["docx"], scope: .content)
        for ticked in [Set<String>(), ["docx"]] {
            let result = QuickFilters.applying(saved, words: "plan OR memo", ticked: ticked, scope: .name)
            XCTAssertTrue(result == ("plan OR memo", ["docx"], .content))
        }
        XCTAssertTrue(QuickFilters.isActive(saved, words: "plan OR memo", ticked: ["docx"], scope: .content))
        XCTAssertFalse(QuickFilters.isActive(saved, words: "plan", ticked: ["docx"], scope: .content))
        XCTAssertFalse(QuickFilters.isActive(saved, words: "plan OR memo", ticked: ["docx"], scope: .name))

        // Words alone clear the ticks, and aren't active just because nothing is ticked.
        let words = QuickFilter(name: "W", words: "budget")
        XCTAssertTrue(QuickFilters.applying(words, words: "", ticked: ["pdf"], scope: .both) == ("budget", [], .both))
        XCTAssertFalse(QuickFilters.isActive(words, words: "", ticked: [], scope: .both))

        // A types-only filter with its own scope: clicking it from another scope applies it.
        let names = QuickFilter(name: "N", extensions: ["pdf"], scope: .name)
        XCTAssertTrue(QuickFilters.applying(names, words: "", ticked: ["pdf"], scope: .both) == ("", ["pdf"], .name))
    }

    func testExtensionsAreNormalizedAndCannotCarrySearchSyntax() {
        XCTAssertEqual(
            QuickFilters.normalizedExtensions(" .PDF, docx  txt,.pdf, x)y, \"q\", c++, tar-gz, mp3"),
            ["pdf", "docx", "txt", "mp3"])
        // Decoding normalizes too, so stored data can't inject syntax.
        let json = #"[{"id":"a","name":"A","extensions":["pdf) OR (*","md"],"isBuiltIn":false}]"#
        let decoded = try? JSONDecoder().decode([QuickFilter].self, from: Data(json.utf8))
        // The pieces with brackets or quotes are dropped; a lowercase "or" is just a name (the
        // search operators are uppercase).
        XCTAssertEqual(decoded?.first?.extensions, ["or", "md"])
        XCTAssertEqual(decoded?.first?.query, "ext:or OR ext:md")
        XCTAssertEqual(decoded?.first?.icon, "bookmark")
    }

    func testMigrationKeepsEditsAndTheCustomPreset() throws {
        func legacy(_ custom: [String], pdf: [String] = ["pdf"]) -> Data {
            let items: [[String: Any]] = [
                ["id": "pdf", "name": "PDF", "extensions": pdf, "icon": "doc.fill"],
                ["id": "custom", "name": "Custom", "extensions": custom, "icon": "slider.horizontal.3"],
            ]
            return try! JSONSerialization.data(withJSONObject: items)
        }
        // The old Custom preset is kept as a saved search, first, edited or not.
        let unedited = QuickFilters.migrate(v2: legacy(QuickFilters.legacyCustomDefault))
        XCTAssertEqual(unedited.first?.name, "Text & Data")
        XCTAssertEqual(unedited.first?.extensions, QuickFilters.legacyCustomDefault)
        XCTAssertEqual(Array(unedited.dropFirst()), QuickFilters.defaults())

        let edited = QuickFilters.migrate(v2: legacy(["log", "conf", "c++"], pdf: ["pdf", "PDFA", "p-d"]))
        XCTAssertEqual(edited.first?.extensions, ["log", "conf"])
        XCTAssertFalse(try XCTUnwrap(edited.first).isBuiltIn)
        XCTAssertEqual(edited.first { $0.id == "pdf" }?.extensions, ["pdf", "pdfa"])

        // Emptied lists searched for nothing, so those filters are left out.
        let emptied = QuickFilters.migrate(v2: legacy([], pdf: []))
        XCTAssertFalse(emptied.contains { $0.id == "pdf" })
        XCTAssertFalse(emptied.contains { $0.name == "Text & Data" })
        XCTAssertEqual(emptied.count, QuickFilters.defaults().count - 1)
        // A list of only unusable entries keeps the default.
        XCTAssertEqual(QuickFilters.migrate(v2: legacy(["c++"], pdf: ["p.d.f"])).first { $0.id == "pdf" }?.extensions, ["pdf"])

        for data in [Data("garbage".utf8), nil] {
            let migrated = QuickFilters.migrate(v2: data)
            XCTAssertEqual(migrated.first?.name, "Text & Data")
            XCTAssertEqual(Array(migrated.dropFirst()), QuickFilters.defaults())
        }
    }

    func testMove() {
        let list = ["a", "b", "c"].map { QuickFilter(id: $0, name: $0, words: $0) }
        XCTAssertEqual(QuickFilters.move(list, id: "c", before: "a").map(\.id), ["c", "a", "b"])
        XCTAssertEqual(QuickFilters.move(list, id: "a", before: nil).map(\.id), ["b", "c", "a"])
        XCTAssertEqual(QuickFilters.move(list, id: "a", before: "a").map(\.id), ["a", "b", "c"])
        XCTAssertEqual(QuickFilters.move(list, id: "zzz", before: "a").map(\.id), ["a", "b", "c"])
    }

    func testRestoreBuiltIns() {
        var filters = QuickFilters.defaults()
        filters.removeAll { $0.id == "pdf" }
        filters[0].extensions = ["doc"]
        let saved = QuickFilter(name: "Mine", words: "budget")
        filters.insert(saved, at: 0)
        let restored = QuickFilters.restoreBuiltIns(filters)
        XCTAssertEqual(restored.first, saved)
        XCTAssertEqual(restored.first { $0.id == "alloffice" }, QuickFilters.defaults().first)
        XCTAssertEqual(restored.last?.id, "pdf")
        XCTAssertEqual(restored.count, QuickFilters.defaults().count + 1)
    }
}
