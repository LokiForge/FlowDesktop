import Darwin
import XCTest
@testable import FlowKit

final class ChannelTests: XCTestCase {
    private func socketPath() throws -> String {
        let folder = URL(fileURLWithPath: "/tmp/flow-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        addTeardownBlock { try FileManager.default.removeItem(at: folder) }
        return folder.appendingPathComponent("channel").path
    }

    private func withServer(clientUID: uid_t = geteuid(),
                            handler: @escaping @Sendable (Data) -> Data,
                            test: (String) throws -> Void) throws {
        let path = try socketPath()
        let listener = try Channel.listenAt(path, clientUID: geteuid())
        defer { close(listener) }
        let finished = expectation(description: "Server closed")
        DispatchQueue.global().async {
            defer { finished.fulfill() }
            var descriptor = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&descriptor, 1, 3000) == 1 else { return XCTFail("No client") }
            let fd = accept(listener, nil, nil)
            guard fd >= 0 else { return XCTFail("Failed to accept") }
            defer { close(fd) }
            try? Channel.respond(fd, clientUID: clientUID, handler: handler)
        }
        defer { wait(for: [finished], timeout: 5) }
        try test(path)
    }

    func testMultiChunkRoundTripAndPermissions() throws {
        let request = Data(repeating: 0xAC, count: 2_000_000)
        try withServer(handler: { $0 + Data([1]) }) { path in
            var info = stat()
            XCTAssertEqual(lstat(path, &info), 0)
            XCTAssertEqual(info.st_mode & 0o777, 0o600)
            XCTAssertEqual(info.st_uid, geteuid())
            let response = try Channel.send(request, path: path, serverUID: geteuid())
            XCTAssertEqual(response, request + Data([1]))
        }
    }

    func testEmptyFrame() throws {
        try withServer(handler: { $0 }) { path in
            XCTAssertEqual(try Channel.send(Data(), path: path, serverUID: geteuid()), Data())
        }
    }

    func testServerMustMatch() throws {
        try withServer(handler: { _ in XCTFail("Unexpected client data"); return Data() }) { path in
            XCTAssertThrowsError(try Channel.send(Data([3]), path: path, serverUID: geteuid() + 1)) {
                XCTAssertEqual($0 as? Channel.Failure, .unauthorized)
            }
        }
    }

    func testClientMustMatch() throws {
        try withServer(clientUID: geteuid() + 1, handler: { _ in
            XCTFail("Unexpected client data")
            return Data()
        }) { path in
            XCTAssertThrowsError(try Channel.send(Data([2]), path: path, serverUID: geteuid()))
        }
    }

    func testTimedOutClientDoesNotTerminateServer() throws {
        try withServer(handler: { _ in
            usleep(1_100_000)
            return Data(repeating: 1, count: 300_000)
        }) { path in
            XCTAssertThrowsError(try Channel.send(Data([1]), path: path, serverUID: geteuid(), timeout: 1)) {
                XCTAssertEqual($0 as? Channel.Failure, .timeout)
            }
        }
    }

    func testDoesNotClobberNonSocket() throws {
        let path = try socketPath()
        let file = URL(fileURLWithPath: path)
        try Data([42]).write(to: file)
        XCTAssertThrowsError(try Channel.listenAt(path, clientUID: geteuid()))
        XCTAssertEqual(try Data(contentsOf: file), Data([42]))
    }

    func testOversizedRequest() {
        let data = Data(count: 32 * 1024 * 1024 + 1)
        XCTAssertThrowsError(try Channel.send(data, path: "/unavailable")) {
            XCTAssertEqual($0 as? Channel.Failure, .tooLarge)
        }
    }
}
