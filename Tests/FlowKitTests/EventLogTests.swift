import FlowControl
@testable import FlowKit
import XCTest

final class EventLogTests: XCTestCase {
    private func activity(_ id: String, via: String = "DIRECT") -> Activity {
        Activity(id: id, host: "example.test", ip: "192.0.2.4", via: via,
                 rule: "DomainSuffix example.test", timestamp: Date())
    }

    func testConnectionsInInfoAndClear() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = EventLog(folder: folder)
        log.record("An older event")
        log.record("Problem", level: "error")
        XCTAssertTrue(log.ingestConnections([activity("A"), activity("A")]))
        XCTAssertFalse(log.ingestConnections([activity("A")]))
        let rows = EventLog(folder: folder).recent(limit: 500, filter: nil)
        XCTAssertEqual(rows.count, 3)
        let entry = try XCTUnwrap(rows.first { $0.connection != nil })
        XCTAssertEqual(entry.level, "info")
        XCTAssertEqual(entry.connection?.id, "A")
        XCTAssertTrue(entry.message.contains("192.0.2.4"))
        XCTAssertTrue(entry.message.contains("example.test"))
        XCTAssertTrue(entry.message.contains("DomainSuffix"))
        XCTAssertTrue(entry.message.contains("DIRECT"))
        try log.clear()
        XCTAssertTrue(log.recent(limit: 20, filter: nil).isEmpty)
        let restored = EventLog(folder: folder)
        XCTAssertFalse(restored.ingestConnections([activity("A")]))
        XCTAssertTrue(restored.ingestConnections([activity("A"), activity("B")]))
        XCTAssertEqual(restored.recent(limit: 20, filter: nil).compactMap(\.connection?.id), ["B"])
        XCTAssertTrue(restored.ingestConnections([activity("C", via: "https://secret@example.test/?token=key")]))
        let text = try String(contentsOf: folder.appendingPathComponent("Agent/info.jsonl"), encoding: .utf8)
        XCTAssertFalse(text.contains("secret"))
        XCTAssertFalse(text.contains("token="))
    }

    func testLongRunningConnectionStaysSuppressedAfterChurn() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = EventLog(folder: folder)
        log.ingestConnections([activity("long")])
        for batch in 0..<3 {
            let new = (0..<220).map { activity("new-\(batch)-\($0)") }
            XCTAssertTrue(log.ingestConnections(new + [activity("long")]))
        }
        XCTAssertEqual(log.recent(limit: 1000, filter: nil).count, 500)
        XCTAssertFalse(log.ingestConnections([activity("long")]))
        XCTAssertFalse(EventLog(folder: folder).ingestConnections([activity("long")]))
    }

    func testClearedFailuresDoNotReplay() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let archive = FailureArchive(folder: folder)
        let old = DialFailure(timestamp: Date().addingTimeInterval(-30), host: "example.test", port: 443,
                              reason: "timeout", rule: "DIRECT", network: "TCP")
        archive.ingest([old])
        try archive.clear()
        XCTAssertTrue(archive.records.isEmpty)
        let restored = FailureArchive(folder: folder)
        XCTAssertTrue(restored.records.isEmpty)
        let new = DialFailure(host: old.host, port: 443, reason: "timeout", rule: "DIRECT", network: "TCP")
        XCTAssertEqual(restored.ingest([old, new]).map(\.id), [new.id])
    }

    func testRedactionPermissionsAndPersistence() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        try fm.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o750])
        let log = EventLog(folder: folder)
        log.record("订阅失败：HTTPS://name:secret@private.example/feed?token=sensitive\n" +
                   #"vmess://private-data https:\/\/private.example https%3A%2F%2Fprivate.example"#,
                   level: "error")
        log.record(String(repeating: "字", count: 600))
        let directory = folder.appendingPathComponent("Agent")
        let file = directory.appendingPathComponent("error.jsonl")
        XCTAssertEqual(try fm.attributesOfItem(atPath: folder.path)[.posixPermissions] as? Int, 0o750)
        XCTAssertEqual(try fm.attributesOfItem(atPath: directory.path)[.posixPermissions] as? Int, 0o700)
        XCTAssertEqual(try fm.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int, 0o600)
        let contents = try String(contentsOf: file, encoding: .utf8)
        let lines = contents.split(separator: "\n")
        XCTAssertEqual(lines.count, 1)
        let row = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: String])
        XCTAssertEqual(row["level"], "error")
        _ = try Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(XCTUnwrap(row["timestamp"]))
        for secret in ["secret", "sensitive", "private", "HTTPS", "vmess"] {
            XCTAssertFalse(contents.contains(secret))
        }
        let restored = EventLog(folder: folder)
        XCTAssertEqual(restored.recent(limit: 1, filter: "info").first?.message.count, 512)
        XCTAssertEqual(restored.recent(limit: 1, filter: " ERROR ").first?.level, "error")
        XCTAssertEqual(restored.recent(limit: 1, filter: "失败").count, 1)
        XCTAssertTrue(restored.recent(limit: -1, filter: nil).isEmpty)
    }

    func testKeepsNewest500PerLevel() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let log = EventLog(folder: folder)
        log.record("Earlier", level: "error")
        for index in 0...500 { log.record("Event \(index)") }
        let history = EventLog(folder: folder).recent(limit: 1000, filter: nil)
        XCTAssertEqual(history.count, 501)
        XCTAssertEqual(history.first?.message, "Event 500")
        XCTAssertEqual(history.last?.message, "Earlier")
        let contents = try String(contentsOf: folder.appendingPathComponent("Agent/info.jsonl"), encoding: .utf8)
        let lines = contents.split(separator: "\n")
        XCTAssertEqual(lines.count, 500)
        XCTAssertTrue(try XCTUnwrap(lines.first).contains("\"Event 1\""))
        XCTAssertTrue(try XCTUnwrap(lines.last).contains("\"Event 500\""))
    }

    func testFailureArchiveKeepsDistinctAttemptsAndDeduplicatesIDs() throws {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: folder) }
        let archive = FailureArchive(folder: folder)
        let items = (0...500).map { index in
            DialFailure(timestamp: Date(timeIntervalSince1970: Double(index)), host: "example.test",
                        port: 443, reason: "timeout", rule: "DIRECT", network: "TCP")
        }
        let initial = archive.ingest([items[0], items[1], items[1]])
        XCTAssertEqual(initial.map(\.id), [items[1].id, items[0].id])
        XCTAssertEqual(archive.ingest(items).count, 499)
        let restored = FailureArchive(folder: folder)
        XCTAssertEqual(restored.records.map(\.id), items.dropFirst().reversed().map(\.id))
        XCTAssertTrue(restored.ingest([items[500]]).isEmpty)
        let path = folder.appendingPathComponent("Agent/direct-failures.jsonl")
        XCTAssertEqual(try fm.attributesOfItem(atPath: path.path)[.posixPermissions] as? Int, 0o600)
        let lines = try String(contentsOf: path, encoding: .utf8).split(separator: "\n")
        XCTAssertEqual(lines.count, 500)
        XCTAssertTrue(try XCTUnwrap(lines.first).contains(items[1].id.uuidString))
        XCTAssertTrue(try XCTUnwrap(lines.last).contains(items[500].id.uuidString))
    }
}
