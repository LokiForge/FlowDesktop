import Foundation
import FlowKit
import XCTest

final class RulesTests: XCTestCase {
    func testOnlyNormalizedHostIsPersisted() throws {
        let rule = try RoutingRule("  HTTPS://Codex.Example.cn.:443/test?token=secret\n", decision: .proxy)
        XCTAssertEqual(rule.id, "codex.example.cn")
        XCTAssertEqual(try RoutingRule("例子.中国", decision: .direct).value, "xn--fsqu00a.xn--fiqs8s")
        let stored = try JSONEncoder().encode(rule)
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("secret"))
        XCTAssertEqual(try JSONDecoder().decode(RoutingRule.self, from: stored), rule)
    }

    func testAddressAndNetworkCanonicalization() throws {
        let cases = [
            "203.0.113.122/32": "203.0.113.122",
            "10.1.255.255/17": "10.1.128.0/17",
            "0.0.0.0/0": "0.0.0.0/0",
            "https://[2001:db8::1]:443/path": "2001:db8::1",
            "2001:0db8::1/128": "2001:db8::1",
            "2001:db8:ffff:ffff::1/33": "2001:db8:8000::/33"
        ]
        for (input, expected) in cases {
            let rule = try RoutingRule(input, decision: .direct)
            XCTAssertEqual(rule.value, expected, input)
            XCTAssertEqual(try JSONDecoder().decode(RoutingRule.self, from: JSONEncoder().encode(rule)), rule)
        }
    }

    func testInvalidTargetsRejectedEvenDuringDecoding() {
        for input in ["", ".", "..", "127.1", "010.0.0.1", "256.0.0.1", "10.0.0.1/33", "::1/129",
                      "::1%", "1.1.1.1/1/2", "https://user@host.com", "a..b", "example.com/2",
                      "example.com:443", "a.com,DIRECT", "evil\nhost.cn", "-abc.de", "a-.b", "*.com",
                      "127.0.0.1\u{0}a", String(repeating: "a", count: 64) + ".cn"] {
            XCTAssertThrowsError(try RoutingRule(input, decision: .proxy), input)
        }
        let data = Data(#"{"decision":"direct","value":"foo.com,PROXY"}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(RoutingRule.self, from: data))
    }

    func testSpecificOverridesBeforeMainlandDefaults() throws {
        let rules = try Routing.rules([
            RoutingRule("203.0.113.0/24", decision: .direct),
            RoutingRule("example.cn", decision: .direct),
            RoutingRule("203.0.113.122", decision: .proxy),
            RoutingRule("codex.example.cn", decision: .proxy),
            RoutingRule("2001:db8::1", decision: .direct)
        ])
        XCTAssertEqual(Array(rules.prefix(5)), [
            "DOMAIN-SUFFIX,codex.example.cn,PROXY",
            "DOMAIN-SUFFIX,example.cn,DIRECT",
            "IP-CIDR6,2001:db8::1/128,DIRECT,no-resolve",
            "IP-CIDR,203.0.113.122/32,PROXY,no-resolve",
            "IP-CIDR,203.0.113.0/24,DIRECT,no-resolve"
        ])
        XCTAssertTrue(rules.dropFirst(5).contains("DOMAIN-SUFFIX,cn,DIRECT"))
        XCTAssertEqual(rules.last, "MATCH,PROXY")
        XCTAssertThrowsError(try Routing.rules([
            RoutingRule("EXAMPLE.COM.", decision: .proxy), RoutingRule("example.com", decision: .direct)
        ]))
    }

    func testProvidersAreBundledAndOffline() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appending(path: "Resources")
        let defaults = try Routing.rules([])
        let directory = root.appending(path: "rules")
        let providers = Routing.providers(in: directory)
        XCTAssertEqual(providers.count, 4)
        for (name, fields) in providers {
            XCTAssertEqual(fields["type"], "file")
            XCTAssertNil(fields["url"])
            XCTAssertTrue(defaults.contains { $0.hasPrefix("RULE-SET,\(name),DIRECT") })
            let file = directory.appending(path: "\(name).mrs")
            XCTAssertEqual(fields["path"], file.path)
            XCTAssertFalse(try Data(contentsOf: file).isEmpty)
        }
    }
}
