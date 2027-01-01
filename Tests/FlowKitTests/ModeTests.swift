import XCTest
@testable import FlowKit

final class ModeTests: XCTestCase {
    func testUpgradeAndModePersistence() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var library = Library()
        let rule = try RoutingRule("codex.example.cn", decision: .proxy)
        library.rules = [rule]
        library.selection = "Beta"
        // Old libraries have no mode field.
        try library.save(at: folder)
        library = try Library.read(at: folder)
        XCTAssertEqual(library.mode, .bypass)
        XCTAssertEqual(library.rulePages.map(\.name), ["绕过大陆", "全局", "直连"])
        XCTAssertTrue(library.rulePages.allSatisfy(\.isBuiltin))
        for mode in [RoutingMode.global, .direct, .bypass] {
            library.mode = mode
            try library.save(at: folder)
            library = try Library.read(at: folder)
            XCTAssertEqual(library.mode, mode)
            XCTAssertEqual(library.profile.mode, mode)
            XCTAssertEqual(library.profile.rules, mode == .bypass ? [rule] : [])
            XCTAssertEqual(library.rules, [rule])
            XCTAssertEqual(library.profile.selection, "Beta")
        }
    }

    func testIndependentCopiesAndPersistence() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var library = Library()
        let rule = try RoutingRule("example.com", decision: .proxy)
        try library.editPage("绕过大陆", rules: [rule])
        let first = try library.duplicatePage("绕过大陆", name: " Work ")
        XCTAssertEqual(library.activePage.id, "绕过大陆")
        XCTAssertEqual(library.rulePages.last?.name, "Work")
        XCTAssertThrowsError(try library.duplicatePage(first, name: "work"))
        XCTAssertThrowsError(try library.renamePage(first, name: "  "))
        XCTAssertThrowsError(try library.editPage(first, rules: [rule, rule]))
        let second = try library.duplicatePage(first, name: "Office")
        try library.editPage(first, rules: [])
        try library.activatePage(second)
        try library.renamePage(second, name: "工作")
        XCTAssertThrowsError(try library.deletePage(second))
        XCTAssertThrowsError(try library.activatePage("missing"))
        try library.save(at: folder)
        library = try Library.read(at: folder)
        XCTAssertEqual(library.activePage.id, second)
        XCTAssertEqual(library.activePage.name, "工作")
        XCTAssertFalse(library.activePage.isBuiltin)
        XCTAssertEqual(library.profile.rules, [rule])
        XCTAssertEqual(library.rulePages.first { $0.id == first }?.rules, [])
        try library.deletePage(first)
        XCTAssertEqual(library.rulePages.count, 4)
        XCTAssertEqual(library.rules, [rule])
        for page in library.rulePages.filter(\.isBuiltin) {
            XCTAssertThrowsError(try library.deletePage(page.id))
            XCTAssertThrowsError(try library.renamePage(page.id, name: "Other"))
            if page.mode != .bypass { XCTAssertThrowsError(try library.editPage(page.id, rules: [rule])) }
        }
    }

    func testLiveModeChangesKeepSelectedNodeAndRestoreOverrides() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = root.appending(path: ".vendor/mihomo")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path),
                          "Run Scripts/fetch-core.sh to enable local Mihomo tests.")
        let engine = try Engine(resources: root.appending(path: "Resources"), tun: false, binary: binary)
        defer { engine.stop() }
        let feed = Data("""
        hysteria2://example@127.0.0.1:9443?sni=example.test#Alpha
        hysteria2://example@127.0.0.1:9444?sni=example.test#Beta
        """.utf8).base64EncodedData()
        let custom = try RoutingRule("codex.example.cn", decision: .proxy)
        var library = Library()
        let source = try Feed(name: "Test", url: URL(string: "https://example.test/feed")!)
        library.entries = [Entry(feed: source, data: feed)]
        library.selection = "Beta"
        library.rules = [custom]
        let direct = try library.duplicatePage("直连", name: "直连副本")
        let global = try library.duplicatePage("全局", name: "全局副本")
        try library.editPage(direct, rules: [custom])
        try library.editPage(global, rules: [RoutingRule("example.org", decision: .direct)])
        for id in ["绕过大陆", direct, "直连", global, "全局", "绕过大陆"] {
            try library.activatePage(id)
            let state = try engine.apply(library.profile)
            XCTAssertFalse(state.connected)
            XCTAssertEqual(try engine.query("/proxies/PROXY")["now"] as? String, "Beta")
            XCTAssertEqual(try engine.query("/configs")["mode"] as? String, "rule")
            let rules = try XCTUnwrap(engine.query("/rules")["rules"] as? [[String: Any]])
            if id == "绕过大陆" {
                XCTAssertEqual(rules.first?["payload"] as? String, custom.value)
                XCTAssertEqual(rules.first?["proxy"] as? String, "PROXY")
                XCTAssertTrue(rules.contains { $0["payload"] as? String == "cn" && $0["proxy"] as? String == "DIRECT" })
            } else {
                if id == direct || id == global {
                    XCTAssertEqual(rules.count, 2)
                    XCTAssertEqual(rules.first?["payload"] as? String, id == direct ? custom.value : "example.org")
                    XCTAssertEqual(rules.first?["proxy"] as? String, id == direct ? "PROXY" : "DIRECT")
                } else {
                    XCTAssertEqual(rules.count, 1)
                }
                XCTAssertEqual(rules.last?["type"] as? String, "Match")
                XCTAssertEqual(rules.last?["proxy"] as? String, id == direct || id == "直连" ? "DIRECT" : "PROXY")
            }
        }
    }
}
