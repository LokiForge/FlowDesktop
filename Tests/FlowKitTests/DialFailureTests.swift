import Darwin
import XCTest
@testable import FlowKit

final class DialFailureTests: XCTestCase {
    private func line(_ host: String = "one.example", failure: String = "connection refused") -> String {
        #"time="2026-12-13T22:31:27.092202000+08:00" level=warning msg="[TCP] dial DIRECT (match DomainSuffix/example) 198.18.0.1:51698(Flow) --> \#(host):443 error: \#(failure)""#
    }

    func testDirectOnlyAndRedaction() throws {
        let warning = line(failure: "connection refused https://secret.example/token")
        let record = try XCTUnwrap(DialFailure.parse(warning))
        XCTAssertEqual(record.host, "one.example")
        XCTAssertEqual(record.port, 443)
        XCTAssertEqual(record.rule, "DomainSuffix/example")
        XCTAssertEqual(record.reason, "连接被拒绝")
        XCTAssertEqual(record.network, "TCP")
        XCTAssertEqual(record.process, "Flow")
        XCTAssertEqual(Calendar.current.component(.second, from: record.timestamp), 27)
        let encoded = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
        XCTAssertFalse(encoded.contains("secret"))
        XCTAssertFalse(encoded.contains("198.18.0.1"))
        XCTAssertNil(DialFailure.parse(warning.replacingOccurrences(of: "DIRECT", with: "PROXY")))
        XCTAssertNil(DialFailure.parse(warning.replacingOccurrences(of: "warning", with: "info")))
        XCTAssertNil(DialFailure.parse(line("user:pw@one.example")))
        XCTAssertNil(DialFailure.parse(line("one.example/secret")))
    }

    func testProcessNamesAndLegacyRecord() throws {
        let curl = #"time="2026-12-13T23:22:10.680147000+08:00" level=warning msg="[TCP] dial DIRECT (match IPCIDR/127.0.0.1/32) 127.0.0.1:56444(curl) --> 127.0.0.1:56443 error: dial tcp 127.0.0.1:56443: connect: connection refused""#
        XCTAssertEqual(DialFailure.parse(curl)?.process, "curl")
        let name = "浏览器 Helper (Renderer (GPU))"
        let warning = line().replacingOccurrences(of: "198.18.0.1:51698(Flow)", with: "[::1]:51698(\(name))")
        XCTAssertEqual(DialFailure.parse(warning)?.process, name)
        let withPath = line().replacingOccurrences(of: "(Flow)", with: "(/Applications/Flow.app/Contents/MacOS/Flow)")
        XCTAssertEqual(DialFailure.parse(withPath)?.app, "Flow")
        XCTAssertNil(DialFailure.parse(withPath)?.process)
        let withSecrets = line().replacingOccurrences(of: "(Flow)", with: "(https://example.test/token)")
        XCTAssertNil(DialFailure.parse(withSecrets)?.process)
        let missing = try XCTUnwrap(DialFailure.parse(line().replacingOccurrences(of: "(Flow)", with: "")))
        XCTAssertNil(missing.process)
        let oldRecord = try JSONEncoder().encode(missing)
        XCTAssertFalse(String(decoding: oldRecord, as: UTF8.self).contains("process"))
        XCTAssertNil(try JSONDecoder().decode(DialFailure.self, from: oldRecord).process)
    }

    func testIPv6AndClassification() throws {
        let udp = line("[::1]", failure: "lookup host: no such host")
            .replacingOccurrences(of: "TCP", with: "UDP")
            .replacingOccurrences(of: "(match DomainSuffix/example) ", with: "")
        let record = try XCTUnwrap(DialFailure.parse(udp))
        XCTAssertEqual(record.host, "::1")
        XCTAssertEqual(record.network, "UDP")
        XCTAssertEqual(record.reason, "DNS 解析失败")
        XCTAssertEqual(DialFailure.parse(line(failure: "i/o timeout"))?.reason, "连接超时")
        XCTAssertEqual(DialFailure.parse(line(failure: "connection reset by peer"))?.reason, "连接被重置")
        XCTAssertEqual(DialFailure.parse(line(failure: "opaque message"))?.reason, "直连失败")
    }

    func testBoundedPartialLinesAndStableIDs() {
        let log = DialFailureLog()
        log.consume(Data(repeating: 65, count: 50000))
        log.consume(Data((line() + "\n").utf8))
        XCTAssertTrue(log.snapshot().isEmpty)
        let data = Data((0..<105).map { line("\($0).example") + "\n" }.joined().utf8)
        log.consume(data.prefix(60))
        XCTAssertTrue(log.snapshot().isEmpty)
        log.consume(data.dropFirst(60))
        let records = log.snapshot()
        XCTAssertEqual(records.count, 100)
        XCTAssertEqual(records.first?.host, "104.example")
        XCTAssertEqual(records.last?.host, "5.example")
        XCTAssertEqual(log.snapshot().map(\.id), records.map(\.id))
    }

    private func reserveLoopback() throws -> (Int32, Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw FlowError("无法创建测试套接字。") }
        var address = sockaddr_in()
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        address.sin_len = UInt8(length)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var actual = length
        let success = withUnsafeMutablePointer(to: &address) { addr in
            addr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &actual) == 0
            }
        }
        guard success else { close(fd); throw FlowError("无法保留本机测试端口。") }
        return (fd, Int(UInt16(bigEndian: address.sin_port)))
    }

    func testIsolatedLocalConnectionRefused() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let binary = root.appending(path: ".vendor/mihomo")
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path))
        let engine = try Engine(resources: root.appending(path: "Resources"), tun: false, binary: binary)
        defer { engine.stop() }
        let feed = Data("hysteria2://example@127.0.0.1:9444?sni=example.test#Demo".utf8)
        _ = try engine.apply(Profile(sources: [feed.base64EncodedData()], rules: [], mode: .direct))
        let (target, port) = try reserveLoopback()
        let (temporary, inbound) = try reserveLoopback()
        close(temporary)
        let localOnly = """
            mixed-port: \(inbound)
            allow-lan: false
            bind-address: 127.0.0.1
            mode: rule
            log-level: warning
            find-process-mode: always
            tun: {enable: false}
            rules: ["MATCH,DIRECT"]
            """
        _ = try engine.query("/configs?force=true", body: ["payload": localOnly])
        XCTAssertEqual(try engine.query("/configs")["mixed-port"] as? Int, inbound)
        close(target)
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        curl.arguments = ["-q", "--proxytunnel", "--max-time", "1", "--noproxy", "", "--proxy", "http://127.0.0.1:\(inbound)",
                          "http://127.0.0.1:\(port)/"]
        curl.environment = [:]
        curl.standardOutput = FileHandle.nullDevice
        curl.standardError = FileHandle.nullDevice
        try curl.run()
        defer { curl.waitUntilExit() }
        for _ in 0..<40 {
            if let event = try engine.status().failures.last {
                XCTAssertEqual(event.host, "127.0.0.1")
                XCTAssertEqual(event.port, port)
                XCTAssertEqual(event.reason, "连接被拒绝")
                XCTAssertEqual(event.rule, "Match")
                // macOS may deny process lookup for subprocesses of the test runner.
                if let process = event.process { XCTAssertEqual(process, "curl") }
                XCTAssertTrue(try engine.status().failures.contains { $0.id == event.id })
                return
            }
            usleep(25_000)
        }
        XCTFail("Mihomo did not report the local dial failure")
    }
}
