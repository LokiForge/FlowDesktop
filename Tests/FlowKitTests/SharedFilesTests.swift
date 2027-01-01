import XCTest
import FlowControl
import FlowKit

final class SharedFilesTests: XCTestCase {
    func testFileRoundTripAndRecovery() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Agent/config.json")
        let share = SharedFiles(folder: folder)
        var original = Library()
        original.nodes = ["A","B"]
        original.selection = "A"
        try share.publish(original, delays: [:])
        XCTAssertNil(try share.pending(for: original))
        try Data("{".utf8).write(to: file)
        XCTAssertThrowsError(try share.pending(for: original))
        try share.publish(original, delays: [:])
        XCTAssertEqual(try Data(contentsOf: file), Data("{".utf8))
        var next = original
        next.selection = "B"
        let id = try next.duplicatePage("直连", name: "工作")
        try next.editPage(id, rules: [RoutingRule("example.org", decision: .proxy)])
        try next.activatePage(id)
        try JSONEncoder().encode(EditableConfig(next)).write(to: file, options: .atomic)
        let edit = try XCTUnwrap(share.pending(for: original))
        XCTAssertEqual(edit.library.activePage.name, "工作")
        XCTAssertEqual(edit.library.profile, next.profile)
        share.accept(edit)
        try share.publish(edit.library, delays: [:])
        try share.status(edit.library, connected: true)
        XCTAssertNil(try share.pending(for: edit.library))
        let state = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appending(path: "Agent/status.json"))) as? [String:Any]
        XCTAssertEqual(state?["activePage"] as? String, "工作")
        XCTAssertNotNil(state?["appliedSHA256"])
    }
}
