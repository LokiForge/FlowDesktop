import XCTest
@testable import VeyKiteHost

final class SystemProxyTests: XCTestCase {
    let current: [String: Any] = [
        "HTTPEnable": 1, "HTTPProxy": "127.0.0.1", "HTTPPort": 54001,
        "HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 54001,
        "ProxyAutoConfigEnable": 0, "SOCKSEnable": 0, "ExceptionsList": ["local"]
    ]

    func testUndoOnlyOurKeys() {
        let old: [String: Any] = ["HTTPProxy":"old.test", "HTTPEnable":1, "HTTPPort":1234,
                                  "SOCKSEnable":1, "ProxyAutoConfigEnable":1]
        let restored = SystemProxy.restored(current, old: old, port: 54001)
        XCTAssertTrue(NSDictionary(dictionary: restored).isEqual(to: old.merging(
            ["ExceptionsList": ["local"]]) { _, right in right }))
    }

    func testRespectChangedEndpoint() {
        var edited = current
        edited["HTTPPort"] = 7890
        edited["ProxyAutoDiscoveryEnable"] = 1
        let restored = SystemProxy.restored(edited, old: [:], port: 54001)
        XCTAssertEqual(restored["HTTPPort"] as? Int, 7890)
        XCTAssertEqual(restored["ProxyAutoDiscoveryEnable"] as? Int, 1)
        XCTAssertNil(restored["HTTPSProxy"])
    }

    func testUnrelatedPortIsUntouched() {
        XCTAssertFalse(SystemProxy.pointsHere(current, "HTTP", 8888))
        let restored = SystemProxy.restored(current, old: [:], port: 8888)
        XCTAssertTrue(NSDictionary(dictionary: current).isEqual(to: restored))
    }
}
