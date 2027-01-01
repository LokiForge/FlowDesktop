import XCTest
@testable import FlowKit

final class TestLinksTests: XCTestCase {
    func testEditingSelectionAndRemoval() throws {
        var links = TestLinks()
        let first = links.selected
        let second = links.items[1]
        links.choose(second)
        XCTAssertEqual(links.selected, second)
        XCTAssertThrowsError(try links.save(first, replacing: second))
        try links.save("https://example.org/ping", replacing: second)
        XCTAssertEqual(links.selected, "https://example.org/ping")
        try links.save("https://example.org/new")
        links.remove(first)
        XCTAssertEqual(links.selected, "https://example.org/new")
        links.remove(links.selected)
        links.remove(links.selected)
        XCTAssertEqual(links.items, ["https://example.org/ping"])
        XCTAssertEqual(links.selected, links.items[0])
    }

    func testLibraryMigrationAndReload() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Library().save(at: folder)
        var saved = try Library.read(at: folder)
        XCTAssertEqual(saved.testLinks.selected, "https://www.gstatic.com/generate_204")
        try saved.testLinks.save("https://example.com/204")
        try saved.save(at: folder)
        XCTAssertEqual(try Library.read(at: folder).testLinks.selected, "https://example.com/204")
    }

    func testQueryPassedUnchanged() throws {
        let input = "https://example.com/test?q=a%20b&timeout=1&b=1+1"
        let url = try XCTUnwrap(URLComponents(string: Engine.delayPath(input)))
        XCTAssertEqual(url.queryItems?.map(\.value), [input, "4500"])
    }
}
