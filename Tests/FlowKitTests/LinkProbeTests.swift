import XCTest
@testable import FlowKit

final class LinkProbeTests: XCTestCase {
    func testNormalizesTarget() throws {
        XCTAssertEqual(try LinkProbe.parse(" example.org:8443/check?t=42#info ").absoluteString,
                       "https://example.org:8443/check?t=42")
        XCTAssertEqual(try LinkProbe.parse("http://127.0.0.1:80/").scheme, "http")
        XCTAssertEqual(try LinkProbe.parse("[2001:db8::1]:443/path").absoluteString,
                       "https://[2001:db8::1]:443/path")
        XCTAssertEqual(try LinkProbe.parse("例子.测试").host, "xn--fsqu00a.xn--0zwm56d")
    }

    func testRejectsMalformedAndPrivateInput() {
        for text in ["", "//host", "https://", "http:///path", "file:///etc/hosts", "javascript:123",
                     "ftp://example.org", "user:pass@example.org", "https://@example.org",
                     "example.org:65536", "example.org:", "example.org:0", "example.org:abc",
                     "[::gg]", "256.1.2.3", "invalid..org", "-bad.org", "a b", "a\nb",
                     "example.org/%0D", "example.org/%xz", "example.org/" + String(repeating: "a", count: 2048)] {
            XCTAssertThrowsError(try LinkProbe.parse(text), text)
        }
    }
}
