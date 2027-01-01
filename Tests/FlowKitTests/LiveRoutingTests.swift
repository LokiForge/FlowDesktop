import Darwin
import XCTest
@testable import FlowKit

final class LiveRoutingTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private let node = ["name": "Loopback", "type": "direct"]

    // Let the OS assign ports. The destination only needs a listen queue to keep
    // the CONNECT tunnels alive throughout the reload.
    private func loopback(port: UInt16 = 0) throws -> (fd: Int32, port: UInt16) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        address.sin_port = port.bigEndian
        var length = socklen_t(address.sin_len)
        let success = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                if port != 0 { return Darwin.connect(fd, $0, length) == 0 }
                return Darwin.bind(fd, $0, length) == 0 && listen(fd, 8) == 0 &&
                    getsockname(fd, $0, &length) == 0
            }
        }
        guard success else { close(fd); throw POSIXError(.ECONNREFUSED) }
        return (fd, UInt16(bigEndian: address.sin_port))
    }

    private func openTunnels(_ engine: Engine, hosts: [String]) throws {
        let server = try loopback()
        addTeardownBlock { close(server.fd) }
        let proxy = try loopback()
        close(proxy.fd)
        // Keep the actual file provider. Inline nodes do not exercise Mihomo's
        // provider lifecycle when the core reloads an otherwise unchanged feed.
        let data = try Data(contentsOf: engine.configFile)
        var config = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        config["port"] = proxy.port
        config["hosts"] = Dictionary(uniqueKeysWithValues: hosts.map { ($0, "127.0.0.1") })
        let payload = try JSONSerialization.data(withJSONObject: config, options: [.withoutEscapingSlashes])
        _ = try engine.query("/configs?force=true", body: ["payload": String(decoding: payload, as: UTF8.self)])
        for host in hosts {
            let client = try loopback(port: proxy.port)
            addTeardownBlock { close(client.fd) }
            let target = "\(host):\(server.port)"
            let request = "CONNECT \(target) HTTP/1.1\r\nHost: \(target)\r\n\r\n"
            try FileHandle(fileDescriptor: client.fd, closeOnDealloc: false).write(contentsOf: Data(request.utf8))
        }
    }

    private func connections(_ engine: Engine, count: Int) throws -> [Activity] {
        var items = try engine.status().activity
        for _ in 0..<100 {
            if items.count == count { break }
            usleep(10_000)
            items = try engine.status().activity
        }
        XCTAssertEqual(items.count, count)
        return items
    }

    private func flipRule(from: Decision, to: Decision) throws {
        let binary = root.appending(path: ".vendor/mihomo")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path),
                          "Run Scripts/fetch-core.sh to enable local Mihomo tests.")
        let engine = try Engine(resources: root.appending(path: "Resources"), tun: false, binary: binary)
        defer { engine.stop() }
        let feed = try JSONSerialization.data(withJSONObject: ["proxies": [node]])
        let exceptions = try [RoutingRule("keep.example.test", decision: .direct),
                              RoutingRule("always.proxy.test", decision: .proxy)]
        let before = try RoutingRule("example.test", decision: from)
        let after = try RoutingRule("example.test", decision: to)
        let profile = Profile(sources: [feed], rules: [before] + exceptions, mode: .direct)
        _ = try engine.apply(profile)
        let targets = ["example.test", "www.example.test"]
        let controls = ["keep.example.test", "otherexample.test", "always.proxy.test"]
        try openTunnels(engine, hosts: targets + controls)
        let old = try connections(engine, count: targets.count + controls.count)
        XCTAssertEqual(Set(old.map(\.host)), Set(targets + controls))
        XCTAssertEqual(old.first { $0.host == "always.proxy.test" }?.via, "Loopback")
        for item in old where targets.contains(item.host) {
            XCTAssertEqual(item.isDirect, from == .direct)
            XCTAssertEqual(item.rule, "DomainSuffix example.test")
        }

        // A failed update must not tear down connections on the restored rules.
        let bad = Profile(sources: [feed, Data("not a feed".utf8)], rules: [after] + exceptions, mode: .direct)
        XCTAssertThrowsError(try engine.apply(bad))
        XCTAssertEqual(Set(try engine.status().activity.map(\.id)), Set(old.map(\.id)))

        let updated = Profile(sources: [feed], rules: [after] + exceptions, mode: .direct)
        let snapshot = try engine.apply(updated)
        XCTAssertEqual(snapshot.closedConnections, targets.count)
        XCTAssertNil(snapshot.connectionWarning)
        let remaining = try connections(engine, count: controls.count)
        XCTAssertEqual(Set(remaining.map(\.id)), Set(old.filter { controls.contains($0.host) }.map(\.id)))
        let rules = try XCTUnwrap(engine.query("/rules")["rules"] as? [[String: Any]])
        let changed = rules.first { $0["payload"] as? String == "example.test" }
        XCTAssertEqual(changed?["proxy"] as? String, to == .direct ? "DIRECT" : "PROXY")
    }

    func testMoveToProxy() throws { try flipRule(from: .direct, to: .proxy) }
    func testMoveToDirect() throws { try flipRule(from: .proxy, to: .direct) }
}
