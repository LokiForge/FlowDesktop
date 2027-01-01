import XCTest
@testable import FlowKit

final class ManualNodeTests: XCTestCase {
    private let server = "127.0.0.1:9443"
    private let uuid = "00000000-0000-4000-8000-000000000000"

    func testFragmentAndCustomNamePreserveConnectionParameters() throws {
        let address = "trojan://secret@\(server)?sni=example.test&path=%2Fws"
        let original = try ManualNode(link: "  \(address)#Old%20Name ")
        XCTAssertEqual(original.link, address + "#Old%20Name")
        XCTAssertEqual(original.name, "")
        let renamed = try ManualNode(link: original.link, name: " 香港 #1 + 20% ")
        XCTAssertTrue(renamed.link.hasPrefix(address + "#"))
        XCTAssertEqual(renamed.link.split(separator: "#").count, 2)
        XCTAssertEqual(String(renamed.link.dropFirst(address.count + 1)).removingPercentEncoding, "香港 #1 + 20%")
    }

    func testRejectsOtherSourcesAndUnsafeTextWithoutEchoingSecrets() {
        let link = "hy2://secret@\(server)"
        for input in ["", "ss://", "ss://#name", "https://example.test/feed?secret", "http://\(server)",
                      "file:///secret", "vmess://secret", "\(link)\n\(link)", "\(link)\u{2028}\(link)",
                      "\(link)\0", "\(link)%0A", "\(link)#%0d", "\(link)#https%3A%2F%2Fsecret",
                      "\(link) " + link, link + String(repeating: "a", count: 16384)] {
            XCTAssertThrowsError(try ManualNode(link: input)) {
                XCTAssertFalse($0.localizedDescription.contains("secret"))
            }
        }
        for label in ["A\nB", "\t", "https://example.test/secret", String(repeating: "x", count: 257)] {
            XCTAssertThrowsError(try ManualNode(link: link, name: label))
        }
    }

    func testVMessUpdatesEmbeddedNameAndPreservesFields() throws {
        let fields = ["add": "127.0.0.1", "port": "9443", "id": uuid, "ps": "原名", "net": "tcp"]
        let encoded = try JSONEncoder().encode(fields).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        for name in ["", "新名"] {
            let node = try ManualNode(link: "vmess://" + encoded, name: name)
            let data = try XCTUnwrap(Data(base64Encoded: String(node.link.dropFirst("vmess://".count))))
            var expected = fields
            if !name.isEmpty { expected["ps"] = name }
            XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: data), expected)
        }
    }

    private func validated(_ library: Library) throws -> Library {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = root.appending(path: ".vendor/mihomo")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path))
        return try library.validated(resources: root.appending(path: "Resources"), binary: binary)
    }

    func testMixedLinksWithLocalEngine() throws {
        let ss = Data("aes-128-gcm:secret".utf8).base64EncodedString()
        let vmess = try JSONEncoder().encode(["add": "127.0.0.1", "port": "9443", "id": uuid,
                                              "aid": "0", "net": "tcp", "scy": "auto"]).base64EncodedString()
        let links = ["vless://\(uuid)@\(server)?security=tls&type=tcp#One", "hy2://secret@\(server)#Two",
                     "trojan://secret@\(server)#Three", "ss://\(ss)@\(server)#Four",
                     "tuic://\(uuid):secret@\(server)#Five", "vmess://\(vmess)", "hysteria2://secret@\(server)"]
        var library = Library()
        for link in links { try library.addNode(ManualNode(link: link)) }
        let state = try validated(library)
        XCTAssertEqual(state.profile.sources.count, 1)
        XCTAssertEqual(state.nodes.count, links.count)
        XCTAssertEqual(state.manualNodes.map(\.name), state.nodes)
        XCTAssertEqual(state.nodes.prefix(5), ["One", "Two", "Three", "Four", "Five"])
        XCTAssertTrue(state.nodes.suffix(2).allSatisfy { !$0.isEmpty && !$0.contains("secret") })
    }

    func testStandaloneNodePersistsAndCanBeRemoved() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let node = try ManualNode(link: "trojan://secret@\(server)#Original", name: "独立节点")
        var library = Library()
        try library.addNode(node)
        XCTAssertThrowsError(try library.addNode(node))
        try validated(library).save(at: folder)
        var restored = try Library.read(at: folder)
        XCTAssertTrue(restored.entries.isEmpty)
        XCTAssertEqual(restored.manualNodes.map(\.id), [node.id])
        XCTAssertEqual(restored.manualNodes.map(\.link), [node.link])
        XCTAssertEqual(restored.nodes, ["独立节点"])
        XCTAssertEqual(restored.selection, "独立节点")
        restored.removeNode(node.id)
        try validated(restored).save(at: folder)
        let empty = try Library.read(at: folder)
        XCTAssertTrue(empty.manualNodes.isEmpty)
        XCTAssertTrue(empty.profile.sources.isEmpty)
        XCTAssertTrue(empty.nodes.isEmpty)
        XCTAssertNil(empty.selection)
    }

    func testUnnamedNodesAreDistinctAndCannotBePastedTwice() throws {
        var library = Library()
        let first = "trojan://secret@\(server)"
        try library.addNode(ManualNode(link: first))
        XCTAssertThrowsError(try library.addNode(ManualNode(link: first)))
        try library.addNode(ManualNode(link: "trojan://other@\(server)"))
        library = try validated(library)
        XCTAssertEqual(Set(library.nodes).count, 2)
        XCTAssertTrue(library.nodes.allSatisfy { $0.hasPrefix("TROJAN") })
    }

    func testManualSelectionFollowsProviderRenumbering() throws {
        let pending = Feed(name: "Pending", link: "https://example.test/pending")
        let cached = Feed(name: "Cached", link: "https://example.test/cached")
        let data = Data("hy2://secret@\(server)#A\ntrojan://secret@\(server)#B".utf8)
        let node = try ManualNode(link: "vless://\(uuid)@\(server)#Local")
        var library = Library()
        library.entries = [Entry(feed: pending), Entry(feed: cached, data: data)]
        try library.addNode(node)
        library = try validated(library)
        XCTAssertEqual(library.entries.map(\.count), [0, 2])
        XCTAssertEqual(library.nodes, ["A", "B", "[2] Local"])
        XCTAssertEqual(library.manualNodes.map(\.name), ["[2] Local"])

        library.selection = "[2] Local"
        library.entries[0] = Entry(feed: pending, data: Data("hy2://secret@\(server)#New".utf8))
        library = try validated(library)
        XCTAssertEqual(library.entries.map(\.count), [1, 2])
        XCTAssertEqual(library.manualNodes.map(\.name), ["[3] Local"])
        XCTAssertEqual(library.selection, "[3] Local")
        library.removeNode(node.id)
        library = try validated(library)
        XCTAssertTrue(library.manualNodes.isEmpty)
        XCTAssertEqual(library.nodes, ["New", "[2] A", "[2] B"])
        XCTAssertEqual(library.entries.map(\.feed), [pending, cached])
        XCTAssertEqual(library.entries.last?.data, data)
        XCTAssertEqual(library.selection, "New")
    }

    func testEngineRejectsUnrecognizedLinkWithoutReplacingSavedLibrary() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        var library = Library()
        try library.addNode(ManualNode(link: "hy2://secret@\(server)#Good"))
        library = try validated(library)
        try library.save(at: folder)
        try library.addNode(ManualNode(link: "ss://invalid#Bad"))
        XCTAssertThrowsError(try validated(library).save(at: folder))
        let restored = try Library.read(at: folder)
        XCTAssertEqual(restored.nodes, ["Good"])
        XCTAssertEqual(restored.manualNodes.map(\.name), ["Good"])
        XCTAssertEqual(restored.selection, "Good")
    }
}
