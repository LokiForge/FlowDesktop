import XCTest
@testable import FlowKit

final class ProcessIdentityTests: XCTestCase {
    func testApplicationAndNestedHelper() throws {
        let meta = ["process": "Demo Helper (Network)",
                    "processPath": "/Users/username/Applications/Demo.app/Contents/Frameworks/Demo Helper.app/Contents/MacOS/Demo Helper (Network)"]
        let owner = ProcessIdentity.source(meta)
        XCTAssertEqual(owner.app, "Demo")
        XCTAssertNil(owner.process)
        let activity = Activity(id: "synthetic", host: "example.test", ip: "", via: "DIRECT",
                                rule: "Match", timestamp: Date(), process: owner.process, app: owner.app)
        let stored = try JSONEncoder().encode(activity)
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("username"))
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains("process"))
        let failure = DialFailure(host: "example.test", port: 443, reason: "timeout", rule: "Match",
                                  network: "TCP", process: meta["processPath"])
        XCTAssertEqual(failure.app, "Demo")
        XCTAssertNil(failure.process)
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(failure), as: UTF8.self).contains("Helper"))
        XCTAssertEqual(try JSONDecoder().decode(Activity.self, from: stored).app, "Demo")
    }

    func testMissingOrInvalidMetadataAndLegacy() throws {
        let tool = ProcessIdentity.source(["processPath": "/usr/bin/curl"])
        XCTAssertEqual(tool.process, "curl")
        XCTAssertNil(tool.app)
        XCTAssertNil(ProcessIdentity.source([:]).process)
        XCTAssertNil(ProcessIdentity.name("https://example.test/key"))
        XCTAssertNil(ProcessIdentity.name("bad\nname"))
        let old = Data(#"{"id":"test","host":"example.test","ip":"","via":"DIRECT","rule":"Match","timestamp":0}"#.utf8)
        XCTAssertNil(try JSONDecoder().decode(Activity.self, from: old).process)
    }
}
