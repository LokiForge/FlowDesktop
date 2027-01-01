import XCTest
@testable import FlowKit

final class RoutingChangeTests: XCTestCase {
    private func profile(_ rules: [RoutingRule] = [], mode: RoutingMode = .bypass) -> Profile {
        Profile(sources: [], rules: rules, mode: mode)
    }

    private func connection(_ host: String, ip: String = "", sniff: String = "",
                            direct: Bool = true, started: TimeInterval = 1) -> [String: Any] {
        ["metadata": ["host": host, "destinationIP": ip, "sniffHost": sniff],
         "chains": direct ? ["DIRECT"] : ["Node", "PROXY"],
         "start": Date(timeIntervalSince1970: started).ISO8601Format(.init(includingFractionalSeconds: true))]
    }

    private let reload = Date(timeIntervalSince1970: 20)

    func testDomainMatchUsesSniffedHostAndChecksExistingExit() throws {
        let change = try XCTUnwrap(RoutingChange(from: profile(), to: profile([
            RoutingRule("example.org", decision: .proxy),
            RoutingRule("docs.example.org", decision: .direct)
        ])))
        XCTAssertTrue(change.needsReconnect(connection("", sniff: "CDN.Example.org."), before: reload))
        XCTAssertFalse(change.needsReconnect(connection("badexample.org"), before: reload))
        XCTAssertFalse(change.needsReconnect(connection("www.docs.example.org"), before: reload))
        XCTAssertFalse(change.needsReconnect(connection("example.org", direct: false), before: reload))
        XCTAssertFalse(change.needsReconnect(connection("example.org", sniff: "another.test"), before: reload))
    }

    func testCIDRsExactIPsAndDomainPrecedence() throws {
        let original = try [RoutingRule("192.0.2.128/26", decision: .direct),
                            RoutingRule("protected.test", decision: .direct)]
        let change = try XCTUnwrap(RoutingChange(from: profile(original), to: profile(original + [
            RoutingRule("192.0.2.128/25", decision: .proxy),
            RoutingRule("2001:db8:8000::/33", decision: .proxy),
            RoutingRule("2001:db8::1", decision: .proxy),
            RoutingRule("198.51.100.5", decision: .proxy)
        ])))
        for ip in ["192.0.2.192", "192.0.2.255", "2001:db8:8000::1", "2001:db8::1", "198.51.100.5"] {
            XCTAssertTrue(change.needsReconnect(connection("", ip: ip), before: reload), ip)
        }
        for ip in ["192.0.2.127", "192.0.2.191", "2001:db8:7fff::1", "2001:db8::2", "198.51.100.6", ""] {
            XCTAssertFalse(change.needsReconnect(connection("", ip: ip), before: reload), ip)
        }
        XCTAssertFalse(change.needsReconnect(connection("protected.test", ip: "192.0.2.201"), before: reload))
    }

    func testRemovalAndModeChangesReclassifyOldSocketsOnly() throws {
        let custom = try profile([RoutingRule("example.org", decision: .direct)])
        XCTAssertNil(RoutingChange(from: custom, to: custom))
        let drop = try XCTUnwrap(RoutingChange(from: custom, to: profile()))
        XCTAssertTrue(drop.needsReconnect(connection("example.org"), before: reload))
        XCTAssertFalse(drop.needsReconnect(connection("example.org", started: 21), before: reload))
        XCTAssertFalse(drop.needsReconnect(connection("example.net"), before: reload))
        let toDirect = try XCTUnwrap(RoutingChange(from: profile(), to: profile(mode: .direct)))
        XCTAssertTrue(toDirect.needsReconnect(connection("example.net", direct: false), before: reload))
        XCTAssertFalse(toDirect.needsReconnect(connection("example.net"), before: reload))
    }
}
