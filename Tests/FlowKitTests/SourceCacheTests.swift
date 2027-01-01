import XCTest
import Darwin
import LocalHTTP
@testable import FlowKit

final class SourceCacheTests: XCTestCase {
    private func example(_ id: String) -> Activity {
        Activity(id: id, host: "example.test", ip: "192.0.2.5", via: "DIRECT", rule: "Match", timestamp: Date())
    }

    func testBatchOnceAndNoCrossConnectionReuse() {
        var calls = 0
        let source = SourceEndpoint(ip: "127.0.0.1", port: 30123, udp: false)
        let unknown = SourceEndpoint(ip: "127.0.0.1", port: 30124, udp: true)
        let cache = SourceCache { endpoints in
            calls += 1
            XCTAssertTrue(endpoints.contains(source))
            return [source: SourceCache.Owner(process: nil, app: "App \(calls)")]
        }
        let endpoints = ["1": source, "2": unknown, "3": source]
        var snap = Snapshot()
        var failed = DialFailure(host: "example.test", port: 443, reason: "timeout", rule: "Match", network: "TCP")
        failed.endpoint = source
        for _ in 0..<5 {
            snap.activity = [example("1"), example("2")]
            snap.failures = [failed]
            cache.enrich(&snap, endpoints: endpoints)
            XCTAssertEqual(snap.activity[0].app, "App 1")
            XCTAssertEqual(snap.failures.first?.app, "App 1")
            XCTAssertNil(snap.activity[1].app)
            XCTAssertEqual(calls, 1)
        }
        snap.activity = [example("3")]
        snap.failures = []
        cache.enrich(&snap, endpoints: endpoints)
        XCTAssertEqual(calls, 2)
        XCTAssertEqual(snap.activity[0].app, "App 2")
        XCTAssertNil(snap.activity[0].process)
    }

    func testConflictsAndExpiredSamplesNeverSupplyIdentity() throws {
        let now = Date()
        let endpoint = SourceEndpoint(ip: "198.18.0.1", port: 51234, udp: false)
        func resolve(_ observations: [(String, Int32, Double)]) -> DialFailure {
            let cache = SourceCache { _ in [:] }
            for (host, pid, age) in observations {
                let socket = flow_tcp_owner(destination: inet_addr(host), local_port: endpoint.port,
                                            remote_port: 443, pid: pid)
                cache.remember([socket], owners: [pid: .init(process: nil, app: "App", pid: pid)],
                               at: now.addingTimeInterval(-age))
            }
            var failure = DialFailure(timestamp: now, host: "192.0.2.5", port: 443,
                                      reason: "timeout", rule: "Match", network: "TCP")
            failure.endpoint = endpoint
            var state = Snapshot()
            state.failures = [failure]
            cache.enrich(&state, endpoints: [:])
            return state.failures[0]
        }
        let valid = ("192.0.2.5", Int32(34), 5.0)
        let result = resolve([valid])
        XCTAssertEqual(result.sourceDescription, "App · PID 34")
        let data = try JSONEncoder().encode(result)
        XCTAssertEqual(try JSONDecoder().decode(DialFailure.self, from: data).pid, 34)
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("51234"))
        XCTAssertNil(resolve([valid, ("192.0.2.5", 61, 2)]).pid)
        XCTAssertNil(resolve([("192.0.2.5", 34, 7)]).pid)
        XCTAssertNil(resolve([("192.0.2.5", 34, -1)]).pid)
        XCTAssertNil(resolve([("192.0.2.6", 34, 2)]).pid)
    }

    func testLocalBenchmark() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FLOW_BENCH"] == "1")
        let listener = socket(AF_INET, SOCK_STREAM, 0)
        var handles = [listener]
        defer { for fd in handles { close(fd) } }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let size = socklen_t(addr.sin_len)
        func address(_ fd: Int32, _ call: (Int32, UnsafePointer<sockaddr>, socklen_t)->Int32) throws {
            let code = withUnsafePointer(to: addr) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { call(fd, $0, size) }
            }
            if code != 0 { throw FlowError("socket \(errno)") }
        }
        func local(_ fd: Int32) throws -> sockaddr_in {
            var out = sockaddr_in(), len = size
            let code = withUnsafeMutablePointer(to: &out) { p in
                p.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) }
            }
            if code != 0 { throw FlowError("getsockname") }
            return out
        }
        try address(listener, Darwin.bind)
        XCTAssertEqual(listen(listener, 8), 0)
        addr = try local(listener)
        var endpoints = [String: SourceEndpoint]()
        var input = Snapshot()
        for i in 1...64 {
            let client = socket(AF_INET, SOCK_STREAM, 0)
            handles.append(client)
            try address(client, Darwin.connect)
            handles.append(accept(listener, nil, nil))
            let port = UInt16(bigEndian: try local(client).sin_port)
            endpoints[String(i)] = SourceEndpoint(ip: "127.0.0.1", port: port, udp: false)
            input.activity.append(example(String(i)))
        }
        func measure(_ name: String, _ rounds: Int, _ body: ()->Void) {
            var times = [Double]()
            let cpu = clock()
            for _ in 0..<rounds {
                let t = DispatchTime.now().uptimeNanoseconds
                body()
                times.append(Double(DispatchTime.now().uptimeNanoseconds - t)/1e6)
            }
            let mean = Double(clock()-cpu)*1000 / Double(CLOCKS_PER_SEC) / Double(rounds)
            times.sort()
            print("FLOW_BENCH \(name) medianMs=\(times[rounds/2]) p95Ms=\(times[rounds*95/100]) cpuMs=\(mean)")
        }
        var result = Snapshot()
        let cache = SourceCache(localIP: "127.0.0.1")
        measure("first64", 35) {
            result = input
            SourceCache(localIP: "127.0.0.1").enrich(&result, endpoints: endpoints)
        }
        let found = result.activity.filter { $0.process != nil || $0.app != nil }.count
        print("FLOW_BENCH identified \(found)/64")
        XCTAssertEqual(found, 64)
        result = input
        cache.enrich(&result, endpoints: endpoints)
        measure("repeated64", 1000) {
            result = input
            cache.enrich(&result, endpoints: endpoints)
        }
        measure("idle", 1000) {
            result = Snapshot()
            cache.enrich(&result, endpoints: [:])
        }
    }
}
