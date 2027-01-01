import Darwin
import LocalHTTP
import XCTest
@testable import FlowKit

final class SocketOwnerTests: XCTestCase {
    private func endpoint(_ port: UInt16, _ ip: String = "127.0.0.1", udp: Bool = false) -> flow_endpoint {
        var value = flow_endpoint()
        value.port = port
        value.udp = udp ? 1 : 0
        withUnsafeMutableBytes(of: &value.address) { $0.copyBytes(from: ip.utf8) }
        return value
    }

    private func localSocket(type: Int32) throws -> (Int32, sockaddr_in) {
        let fd = socket(AF_INET, type, 0)
        guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, size) == 0 && getsockname(fd, $0, &size) == 0
            }
        }
        guard bound else { close(fd); throw POSIXError(.EADDRNOTAVAIL) }
        return (fd, address)
    }

    func testBatchLookup() throws {
        let (server, destination) = try localSocket(type: SOCK_STREAM)
        defer { close(server) }
        XCTAssertEqual(listen(server, 1), 0)
        var listener = endpoint(UInt16(bigEndian: destination.sin_port))
        XCTAssertEqual(flow_lookup_owners(&listener, 1), 0)
        let (client, local) = try localSocket(type: SOCK_STREAM)
        let port = UInt16(bigEndian: local.sin_port)
        var address = destination
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(client, $0, socklen_t(destination.sin_len))
            }
        }
        guard result == 0 else { close(client); return XCTFail("Loopback connection failed") }
        let peer = accept(server, nil, nil)
        XCTAssertGreaterThanOrEqual(peer, 0)
        let (udp, datagram) = try localSocket(type: SOCK_DGRAM)
        defer { close(udp) }
        var targets = [endpoint(port), endpoint(port, "127.0.0.2"), endpoint(port, "::ffff:127.0.0.1"),
                       endpoint(UInt16(bigEndian: datagram.sin_port), udp: true), endpoint(port, "invalid")]
        let count = targets.count
        XCTAssertEqual(flow_lookup_owners(&targets, count), 3)
        XCTAssertEqual(targets.map(\.pid), [getpid(), 0, getpid(), getpid(), 0])
        // Only the peer prompted a lookup. The client isn't in /connections.
        let cache = SourceCache(localIP: "127.0.0.1")
        let serverPort = UInt16(bigEndian: destination.sin_port)
        var state = Snapshot()
        state.activity = [Activity(id: "peer", host: "localhost", ip: "", via: "DIRECT",
                                   rule: "Match", timestamp: Date())]
        cache.enrich(&state, endpoints: ["peer": SourceEndpoint(ip: "127.0.0.1", port: serverPort, udp: false)])
        close(client)
        close(peer)
        var closed = endpoint(port)
        XCTAssertEqual(flow_lookup_owners(&closed, 1), 0)
        XCTAssertEqual(closed.pid, 0)
        let stamp = Date().addingTimeInterval(5).ISO8601Format()
        let warning = #"time="\#(stamp)" level=warning msg="[TCP] dial DIRECT (match Match) 127.0.0.1:\#(port) --> 127.0.0.1:\#(serverPort) error: i/o timeout""#
        let failure = try XCTUnwrap(DialFailure.parse(warning))
        state.activity = []
        for _ in 0..<2 {
            state.failures = [failure]
            cache.enrich(&state, endpoints: [:])
            XCTAssertEqual(state.failures[0].pid, getpid())
            XCTAssertNotNil(state.failures[0].app ?? state.failures[0].process)
        }
    }

    func testPathLookupDoesNotTruncate() {
        var path = [CChar](repeating: 0, count: 4096)
        XCTAssertGreaterThan(flow_pid_path(getpid(), &path, 4096), 0)
        XCTAssertEqual(path.first, 47)
        XCTAssertEqual(flow_pid_path(getpid(), &path, 4), 0)
        XCTAssertEqual(path.first, 0)
        XCTAssertEqual(flow_pid_path(0, &path, 4096), 0)
    }
}
