import Foundation
import SQLite3
import XCTest
@testable import FlowKit

final class FeedTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private var resources: URL { root.appending(path: "Resources") }
    private var binary: URL { root.appending(path: ".vendor/mihomo") }

    func testAddingSavesUnvalidatedLinksWithoutChangingTheLiveProfile() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let invalid = Feed(name: "Later", link: "  https://[invalid?token=secret  ")
        let plain = Feed(name: "", link: "http://example.test/private")
        let valid = Feed(name: "", link: "https://example.test/one?secret")
        var library = Library()
        XCTAssertEqual(library.hours, 0)
        library.hours = 1
        let before = library.profile
        XCTAssertEqual(try library.addFeeds([invalid, plain, valid, valid]), 3)
        XCTAssertThrowsError(try library.addFeeds([valid]))
        try library.save(at: folder)
        let restored = try Library.read(at: folder)
        XCTAssertEqual(restored.entries.map(\.feed), [invalid, plain, valid])
        XCTAssertEqual(valid.name, "example.test")
        XCTAssertEqual(restored.profile, before)
        XCTAssertTrue(restored.entries.allSatisfy { $0.pending && $0.updated == nil && $0.count == 0 })
        XCTAssertTrue(restored.dueFeeds(at: .distantFuture).isEmpty)
        // No provider (or even a working engine executable) is needed for pending entries.
        XCTAssertTrue(try restored.validated(resources: folder).nodes.isEmpty)
        for feed in [invalid, plain] {
            do {
                _ = try await restored.refreshing([feed], resources: folder)
                XCTFail("Refreshing must enforce HTTPS")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("HTTPS"))
                XCTAssertFalse(error.localizedDescription.contains("secret"))
            }
        }
    }

    func testRenamingKeepsFeedIdentityCacheAndSchedule() throws {
        let feed = Feed(name: "Old", link: "https://example.test/one", agent: "client/1")
        let other = Feed(name: "Other", link: "https://example.test/two")
        let cached = Entry(feed: feed, data: FeedStub.payload)
        var library = Library()
        library.hours = 6
        library.entries = [cached, Entry(feed: other)]
        try library.editFeed(feed.id, name: " Renamed ", link: " \(feed.link) ", agent: feed.agent)
        let edited = library.entries[0]
        XCTAssertEqual(library.entries.map(\.id), [feed.id, other.id])
        XCTAssertEqual(edited.feed.name, "Renamed")
        XCTAssertEqual(edited.feed.agent, feed.agent)
        XCTAssertEqual(edited.data, cached.data)
        XCTAssertEqual(edited.updated, cached.updated)
        XCTAssertFalse(edited.needsManualRefresh)
        let date = try XCTUnwrap(cached.updated)
        XCTAssertEqual(library.dueFeeds(at: date.addingTimeInterval(6 * 3600 - 1)), [])
        XCTAssertEqual(library.dueFeeds(at: date.addingTimeInterval(6 * 3600)), [edited.feed])
    }

    func testCorrectingAnUnrefreshedLinkUsesTheLatestSavedAddress() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path))
        let original = Feed(name: "Draft", link: "invalid")
        var library = Library()
        library.hours = 1
        try library.addFeeds([original])
        let edited = try library.editFeed(original.id, name: "", link: " https://example.test/new ", agent: "client/2")
        XCTAssertEqual(edited.feed.name, "example.test")
        XCTAssertTrue(edited.pending)
        XCTAssertTrue(library.profile.sources.isEmpty)
        XCTAssertTrue(library.dueFeeds(at: .distantFuture).isEmpty)
        // Even a request that captured the original value must use the edited source.
        let result = try await library.refreshing([original], resources: resources, binary: binary) { feed in
            XCTAssertEqual(feed.link, "https://example.test/new")
            XCTAssertEqual(feed.agent, "client/2")
            return FeedStub.payload
        }
        XCTAssertEqual(result.library.entries.map(\.feed), [edited.feed])
        XCTAssertFalse(result.library.entries[0].needsManualRefresh)
    }

    func testChangingSourceKeepsCachedNodesUntilSuccessfulManualRefresh() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path))
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let feed = Feed(name: "Old", link: "https://example.test/old", agent: "client/1")
        var library = Library()
        library.hours = 1
        library.entries = [Entry(feed: feed, data: FeedStub.payload)]
        library = try library.validated(resources: resources, binary: binary)
        let original = library.profile
        try library.editFeed(feed.id, name: feed.name, link: "https://[invalid", agent: feed.agent)
        try library.save(at: folder)
        library = try Library.read(at: folder)
        XCTAssertEqual(library.entries[0].feed.link, "https://[invalid")
        XCTAssertTrue(library.entries[0].needsManualRefresh)
        XCTAssertTrue(library.dueFeeds(at: .distantFuture).isEmpty)
        do {
            _ = try await library.refreshing([library.entries[0].feed], resources: resources, binary: binary) { _ in
                throw FlowError("无效的 HTTPS 链接")
            }
            XCTFail("Expected an invalid link")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("HTTPS"))
        }
        XCTAssertEqual(library.profile, original)
        XCTAssertEqual(library.nodes, ["Test"])
        XCTAssertEqual(library.selection, "Test")
        XCTAssertEqual(library.entries[0].count, 1)
        try library.editFeed(feed.id, name: "Fixed", link: "https://example.test/new", agent: feed.agent)
        library = try await library.refreshing([library.entries[0].feed], resources: resources, binary: binary) { edited in
            XCTAssertEqual(edited.link, "https://example.test/new")
            return Data("hy2://secret@127.0.0.1:9443#New".utf8)
        }.library
        XCTAssertEqual(library.nodes, ["New"])
        XCTAssertFalse(library.entries[0].needsManualRefresh)
        XCTAssertEqual(library.dueFeeds(at: .distantFuture).map(\.id), [feed.id])
        try library.editFeed(feed.id, name: "Fixed", link: "https://example.test/new", agent: "client/2")
        XCTAssertEqual(library.entries[0].feed.agent, "client/2")
        XCTAssertTrue(library.entries[0].needsManualRefresh)
        XCTAssertTrue(library.dueFeeds(at: .distantFuture).isEmpty)
        XCTAssertEqual(library.nodes, ["New"])
    }

    func testRejectedFeedEditsLeaveLibraryUnchanged() throws {
        let first = Feed(name: "First", link: "https://example.test/one")
        let other = Feed(name: "Other", link: "https://example.test/two")
        var library = Library()
        library.entries = [Entry(feed: first, data: FeedStub.payload), Entry(feed: other)]
        for (id, link) in [(first.id, "  "), (first.id, " \(other.link) "), (UUID(), "https://example.test/new")] {
            XCTAssertThrowsError(try library.editFeed(id, name: "Changed", link: link, agent: "client/2"))
            XCTAssertEqual(library.entries.map(\.feed), [first, other])
            XCTAssertEqual(library.profile.sources, [FeedStub.payload])
            XCTAssertFalse(library.entries[0].needsManualRefresh)
        }
    }

    func testFirstManualRefreshEnablesScheduledRefreshOnlyForThatEntry() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path))
        let first = Feed(name: "First", link: "https://example.test/one")
        let second = Feed(name: "Second", link: "https://example.test/two")
        var library = Library()
        library.hours = 12
        try library.addFeeds([first, second])
        let refreshed = try await library.refreshing([second], resources: resources, binary: binary) { feed in
            XCTAssertEqual(feed.id, second.id)
            return FeedStub.payload
        }.library
        XCTAssertTrue(refreshed.entries[0].pending)
        XCTAssertEqual(refreshed.profile.sources, [FeedStub.payload])
        XCTAssertEqual(refreshed.entries[1].id, second.id)
        let date = try XCTUnwrap(refreshed.entries[1].updated)
        XCTAssertEqual(refreshed.dueFeeds(at: date), [])
        XCTAssertEqual(refreshed.dueFeeds(at: date.addingTimeInterval(12 * 3600)), [second])
        do {
            _ = try await refreshed.refreshing([second], resources: resources, binary: binary) { _ in throw FlowError("离线") }
            XCTFail("Unexpected success")
        } catch {
            XCTAssertEqual(refreshed.entries[1].updated, date)
            XCTAssertEqual(refreshed.profile.sources, [FeedStub.payload])
        }
    }

    func testReadsExistingURLAndCacheFromEarlierReleases() throws {
        struct OldFeed: Encodable {
            let id: UUID, name: String, url: URL, agent: String
        }
        struct OldEntry: Encodable {
            let feed: OldFeed, updated: Date, count: Int, data: Data
        }
        struct OldLibrary: Encodable {
            let entries: [OldEntry], rules = [RoutingRule](), hours = 6
            let selection = "Test", nodes = ["Test"], connectAtLogin = true
        }
        let feed = OldFeed(id: UUID(), name: "Example", url: URL(string: "https://example.test/test")!, agent: "client/1")
        let entry = OldEntry(feed: feed, updated: Date(timeIntervalSince1970: 1234), count: 1, data: FeedStub.payload)
        let encoded = try PropertyListEncoder().encode(OldLibrary(entries: [entry]))
        let restored = try PropertyListDecoder().decode(Library.self, from: encoded)
        let loaded = try XCTUnwrap(restored.entries.first)
        XCTAssertEqual(loaded.id, feed.id)
        XCTAssertEqual(loaded.feed.url, feed.url)
        XCTAssertEqual(loaded.feed.agent, feed.agent)
        XCTAssertEqual(loaded.updated, entry.updated)
        XCTAssertEqual(restored.hours, 6)
        XCTAssertEqual(restored.profile.sources, [entry.data])
        XCTAssertEqual(restored.selection, "Test")
        XCTAssertTrue(restored.manualNodes.isEmpty)
    }

    func testOutOfOrderRefreshKeepsOriginalNodeWhenNamesOverlap() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path))
        let pending = Feed(name: "First", link: "https://example.test/one")
        let active = Feed(name: "Second", link: "https://example.test/two")
        var library = Library()
        try library.addFeeds([pending, active])
        let before = try await library.refreshing([active], resources: resources, binary: binary) { _ in
            Data("hy2://secret@127.0.0.1:9443#Shared".utf8)
        }.library
        XCTAssertEqual(before.selection, "Shared")
        let after = try await before.refreshing([pending], resources: resources, binary: binary) { _ in
            Data("hy2://other@127.0.0.1:9444#Shared".utf8)
        }.library
        XCTAssertEqual(after.nodes, ["Shared", "[2] Shared"])
        XCTAssertEqual(after.selection, "[2] Shared")
        var removed = after
        removed.entries.removeFirst()
        XCTAssertEqual(try removed.validated(resources: resources, binary: binary, previous: after).selection, "Shared")
    }

    func testRefreshAllIsolatesBadLinksAndUnparseableDownloads() async throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path))
        let invalid = Feed(name: "Bad link", link: "invalid")
        let cached = Feed(name: "Cached", link: "https://example.test/cached")
        let valid = Feed(name: "Valid", link: "https://example.test/new")
        let old = Entry(feed: cached, data: FeedStub.payload)
        var library = Library()
        library.entries = [Entry(feed: invalid), old, Entry(feed: valid)]
        var requests = [UUID]()
        let result = try await library.refreshing([invalid, cached, valid], resources: resources, binary: binary) { feed in
            requests.append(feed.id)
            switch feed.id {
            case invalid.id: throw FlowError("链接无效")
            case cached.id: return Data("not a provider".utf8)
            default: return Data("hy2://secret@127.0.0.1:9443#New".utf8)
            }
        }
        XCTAssertEqual(requests, [invalid.id, cached.id, valid.id])
        XCTAssertEqual(result.failures, 2)
        XCTAssertTrue(result.library.entries[0].pending)
        XCTAssertEqual(result.library.entries[1].updated, old.updated)
        XCTAssertEqual(result.library.entries[1].data, old.data)
        XCTAssertEqual(result.library.nodes, ["Test", "[2] New"])
    }

    func testRejectsInsecureURLsAndHeaderInjection() throws {
        for link in ["http://example.test/f", "file:///tmp/test", "https://u:p@example.test",
                     "https://example.test:65536", "https:///empty"] {
            XCTAssertThrowsError(try Feed(name: "", url: XCTUnwrap(URL(string: link))))
        }
        let url = try XCTUnwrap(URL(string: "https://example.test/feed?t=secret"))
        XCTAssertThrowsError(try Feed(name: "", url: url, agent: "agent\r\nOther: value"))
        XCTAssertEqual(try Feed(name: url.absoluteString, url: url).name, "example.test")
    }

    func testReadsEnabledUniqueLinksInOrderWithoutChangingDatabase() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        XCTAssertThrowsError(try FeedLoader.readFeeds(at: file))
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(file.path, &db), SQLITE_OK)
        let sql = """
        CREATE TABLE SubItem(Remarks, Url, UserAgent, Enabled, Sort);
        INSERT INTO SubItem VALUES ('B', 'https://example.test/b', NULL, 1, 2),
            ('A', ' https://example.test/a ', 'client/1', 1, 1),
            ('duplicate', 'https://example.test/a', NULL, 1, 3),
            ('disabled', 'https://example.test/c', NULL, 0, 0),
            ('insecure', 'http://example.test/d', NULL, 1, 0),
            ('empty', NULL, NULL, 1, 4);
        """
        XCTAssertEqual(sqlite3_exec(db, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(db)
        let snapshot = try Data(contentsOf: file)
        let feeds = try FeedLoader.readFeeds(at: file)
        XCTAssertEqual(feeds.map(\.name), ["A", "B"])
        XCTAssertEqual(feeds.map(\.agent), ["client/1", ""])
        XCTAssertEqual(feeds.first?.link, "https://example.test/a")
        XCTAssertEqual(try Data(contentsOf: file), snapshot)
    }

    private func download(_ path: String) async throws -> Data {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FeedStub.self]
        let url = try XCTUnwrap(URL(string: "https://example.test/\(path)?t=secret"))
        let feed = try Feed(name: "test", url: url, agent: "client/1")
        return try await FeedLoader.download(feed, configuration: configuration)
    }

    func testPreservesSubscriptionBytes() async throws {
        let bytes = try await download("success")
        XCTAssertEqual(bytes, FeedStub.payload)
    }

    func testRejectsBadResponsesWithoutDisclosingURLs() async {
        for path in ["html", "empty", "forbidden", "oversized", "network"] {
            do {
                _ = try await download(path)
                XCTFail("Unexpected success for \(path)")
            } catch {
                XCTAssertFalse(error.localizedDescription.contains("secret"))
                XCTAssertFalse(error.localizedDescription.contains("example.test"))
                if path == "forbidden" { XCTAssertTrue(error.localizedDescription.contains("403")) }
            }
        }
    }
}

private final class FeedStub: URLProtocol {
    static let payload = Data("vless://00000000-0000-4000-8000-000000000000@127.0.0.1:9443#Test\n".utf8).base64EncodedData()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "client/1")
        var status = 200
        var headers: [String: String] = [:]
        var body = Self.payload
        switch url.path {
        case "/forbidden": status = 403
        case "/empty": body = Data()
        case "/oversized": headers["Content-Length"] = "9000000"
        case "/html": body = Data(" \n<html>login</html>".utf8)
        case "/network":
            let error = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut,
                                userInfo: [NSLocalizedDescriptionKey: url.absoluteString])
            client?.urlProtocol(self, didFailWithError: error)
            return
        default: break
        }
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
