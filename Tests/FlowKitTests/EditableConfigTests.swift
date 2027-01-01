import FlowControl
import FlowKit
import XCTest

final class EditableConfigTests: XCTestCase {
    private var builtins: [[String: Any]] {
        RoutingMode.allCases.map { ["name": $0.rawValue, "mode": $0.rawValue, "rules": []] }
    }

    private func apply(_ value: [String: Any], to library: Library = Library()) throws -> Library {
        let data = try JSONSerialization.data(withJSONObject: value)
        return try JSONDecoder().decode(EditableConfig.self, from: data).applying(to: library)
    }

    func testExportOmitsSubscriptionAndUnselectedNodes() throws {
        var library = Library()
        let url = try XCTUnwrap(URL(string: "https://example.test/secret"))
        library.entries = [Entry(feed: try Feed(name: "private", url: url), data: Data("hidden".utf8))]
        library.nodes = ["Alpha", "Beta"]
        library.selection = "Alpha"
        library.rules = [try RoutingRule("example.org", decision: .proxy)]
        let data = try JSONEncoder().encode(EditableConfig(library))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(object.keys), ["selectedNode", "activePage", "pages"])
        let pages = try XCTUnwrap(object["pages"] as? [[String: Any]])
        XCTAssertEqual(Set(pages[0].keys), ["name", "mode", "rules"])
        XCTAssertEqual(pages[0]["rules"] as? [[String: String]], [["value": "example.org", "decision": "proxy"]])
        let text = String(decoding: data, as: UTF8.self)
        for field in ["secret", "private", "https", "Beta"] { XCTAssertFalse(text.contains(field)) }
        let saved = try apply(object, to: library)
        XCTAssertEqual(saved.entries.first?.feed.url, url)
        XCTAssertEqual(saved.profile, library.profile)
    }

    func testEditCopiesAndPreserveIDs() throws {
        var library = Library()
        library.nodes = ["Alpha", "Beta"]
        library.selection = "Alpha"
        let retained = try library.duplicatePage("全局", name: "Work")
        let previous = try library.duplicatePage("直连", name: "Old")
        try library.activatePage(previous)
        let pages = builtins + [
            ["name": "Work", "mode": "全局", "rules": [["value": "EXAMPLE.org", "decision": "direct"]]],
            ["name": "New", "mode": "直连", "rules": [["value": "example.cn", "decision": "proxy"]]]
        ]
        let result = try apply(["activePage": "New", "selectedNode": "Beta", "pages": pages], to: library)
        XCTAssertEqual(result.selection, "Beta")
        XCTAssertEqual(result.profile.mode, .direct)
        XCTAssertEqual(result.profile.rules, [try RoutingRule("example.cn", decision: .proxy)])
        XCTAssertFalse(result.rulePages.contains { $0.id == previous })
        let work = try XCTUnwrap(result.rulePages.first(where: { $0.name == "Work" }))
        XCTAssertEqual(work.id, retained)
        XCTAssertEqual(work.rules, [try RoutingRule("example.org", decision: .direct)])
        XCTAssertEqual(try apply(["activePage": "全局", "pages": builtins], to: result).selection, "Beta")
        XCTAssertEqual(library.activePage.id, previous)
    }

    func testRejectInvalidEdits() throws {
        let rule = ["value": "example.org", "decision": "proxy"]
        XCTAssertThrowsError(try apply(["pages": builtins, "activePage": "Missing"]))
        XCTAssertThrowsError(try apply(["pages": builtins, "activePage": "全局", "selectedNode": "Unknown"]))
        XCTAssertThrowsError(try apply(["pages": builtins, "activePage": "全局", "selectdNode": "Typo"]))
        XCTAssertThrowsError(try apply(["pages": Array(builtins.dropLast()), "activePage": "全局"]))
        XCTAssertThrowsError(try apply(["pages": builtins + builtins, "activePage": "全局"]))
        for (index, key, value): (Int, String, Any) in [
            (0, "mode", "全局"), (0, "typo", "extra"), (0, "rules", [rule, rule]),
            (1, "rules", [rule]), (2, "rules", [rule]),
            (0, "rules", [["value": "example.org", "decision": "proxy", "typo": "extra"]])
        ] {
            var pages = builtins
            pages[index][key] = value
            XCTAssertThrowsError(try apply(["pages": pages, "activePage": "全局"]))
        }
    }
}
