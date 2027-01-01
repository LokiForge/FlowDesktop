import Foundation
import XCTest
@testable import FlowKit

final class RuleProviderReadinessTests: XCTestCase {
    private let ready = Dictionary(uniqueKeysWithValues: Routing.providerNames.map { ($0, ["ruleCount": 1]) })

    func testStartupWaitsForAllProvidersInOneResponse() throws {
        var calls = 0
        try Engine.verifyRuleProviders(starting: true) { timeout in
            XCTAssertGreaterThan(timeout, 0)
            calls += 1
            var providers = ready
            switch calls {
            case 1: return [:]
            case 2: providers["private-domain"] = ["ruleCount": 0]
            case 3: providers.removeValue(forKey: "cn-ip")
            default: break
            }
            return ["providers": providers]
        }
        XCTAssertEqual(calls, 4)
    }

    func testReadyProvidersPassOnFirstCheck() throws {
        var calls = 0
        try Engine.verifyRuleProviders(starting: true) { _ in
            calls += 1
            return ["providers": ready]
        }
        XCTAssertEqual(calls, 1)
    }

    func testFailedReloadDoesNotDelayRollback() {
        var calls = 0
        XCTAssertThrowsError(try Engine.verifyRuleProviders(starting: false) { _ in
            calls += 1
            var providers = ready
            providers["private-ip"] = ["ruleCount": 0]
            return ["providers": providers]
        }) { error in
            XCTAssertTrue(error.localizedDescription.contains("private-ip"))
        }
        XCTAssertEqual(calls, 1)
    }

    func testStartupTimesOutWithOnlyTheUnloadedProviders() {
        var calls = 0
        var providers = ready
        providers.removeValue(forKey: "cn-domain")
        providers["private-ip"] = ["ruleCount": 0]
        XCTAssertThrowsError(try Engine.verifyRuleProviders(starting: true) { _ in
            calls += 1
            return ["providers": providers]
        }) { error in
            XCTAssertTrue(error.localizedDescription.contains("加载超时"))
            XCTAssertTrue(error.localizedDescription.contains("cn-domain"))
            XCTAssertTrue(error.localizedDescription.contains("private-ip"))
            XCTAssertFalse(error.localizedDescription.contains("private-domain"))
        }
        XCTAssertGreaterThan(calls, 1)
    }
}

final class EngineTests: XCTestCase {
    private let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    private var resources: URL { root.appending(path: "Resources") }
    private var binary: URL { root.appending(path: ".vendor/mihomo") }

    override func setUpWithError() throws {
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: binary.path),
                          "Run Scripts/fetch-core.sh to enable local Mihomo tests.")
    }

    private func feed(_ name: String) -> Data {
        let links = [
            "vless://00000000-0000-4000-8000-000000000000@127.0.0.1:9443?security=tls&type=tcp#\(name)",
            "hysteria2://example@127.0.0.1:9444?sni=example.test#Beta"
        ]
        return Data(links.joined(separator: "\n").utf8).base64EncodedData()
    }

    func testRetainOriginalProviderNamesAndOrder() throws {
        let engine = try Engine(resources: resources, tun: false, binary: binary)
        let name = "剩余流量：10GB"
        let notice = try XCTUnwrap(name.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed))
        let state = try engine.apply(Profile(sources: [feed(notice)], rules: []))
        XCTAssertEqual(state.nodes, [name, "Beta"])
        XCTAssertEqual(state.counts, [2])
        XCTAssertEqual(state.selection, name)
        let tun = try XCTUnwrap(engine.query("/configs")["tun"] as? [String: Any])
        XCTAssertEqual(tun["enable"] as? Bool, false)
    }

    func testOfflineReloadSelectionAndRollback() throws {
        let engine = try Engine(resources: resources, tun: false, binary: binary)
        defer { engine.stop() }
        let rule = try RoutingRule("codex.example.cn", decision: .proxy)
        let first = try engine.apply(Profile(sources: [feed("Alpha")], rules: [rule]))
        XCTAssertEqual(first.nodes, ["Alpha", "Beta"])
        XCTAssertEqual(first.counts, [2])
        XCTAssertFalse(first.connected)
        try engine.select("Beta")
        let idle = try engine.status()
        XCTAssertEqual(idle.selection, "Beta")
        XCTAssertTrue(idle.activity.isEmpty)
        XCTAssertEqual(idle.upload, 0)
        XCTAssertEqual(idle.download, 0)
        XCTAssertEqual(try engine.query("/proxies/PROXY")["now"] as? String, "Beta")

        let second = try engine.apply(Profile(sources: [feed("Gamma"), feed("Delta")],
                                              rules: [rule], selection: "Beta"))
        XCTAssertEqual(second.nodes, ["Gamma", "Beta", "[2] Delta", "[2] Beta"])
        XCTAssertEqual(second.counts, [2, 2])
        XCTAssertEqual(second.selection, "Beta")

        // The first provider is valid. A failed second provider must restore the entire generation.
        let bad = Profile(sources: [feed("Changed"), Data("not a feed".utf8)], rules: [])
        XCTAssertThrowsError(try engine.apply(bad))
        XCTAssertTrue(engine.running)
        let restored = try engine.query("/proxies/PROXY")
        XCTAssertEqual(restored["all"] as? [String], second.nodes)
        XCTAssertEqual(restored["now"] as? String, "Beta")
        let rules = try XCTUnwrap(engine.query("/rules")["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["payload"] as? String, rule.value)
        XCTAssertEqual(rules.first?["proxy"] as? String, "PROXY")
        engine.stop()
        XCTAssertFalse(engine.running)
        XCTAssertFalse(try engine.status().connected)
    }

    func testReloadReadsBundledRulesWhenStartingInGlobalMode() throws {
        let engine = try Engine(resources: resources, tun: false, binary: binary)
        defer { engine.stop() }
        let sources = [feed("Alpha")]
        _ = try engine.apply(Profile(sources: sources, rules: [], mode: .global))
        let changed = try engine.apply(Profile(sources: sources, rules: [], mode: .bypass))
        XCTAssertNil(changed.connectionWarning)
        XCTAssertEqual(changed.closedConnections, 0)
        let providers = try XCTUnwrap(engine.query("/providers/rules")["providers"] as? [String: [String: Any]])
        for name in ["cn-domain", "cn-ip", "private-domain", "private-ip"] {
            XCTAssertGreaterThan(try XCTUnwrap(providers[name]?["ruleCount"] as? Int), 0, name)
        }
    }

    func testMissingBundledRulesLeaveRunningModeUntouched() throws {
        let missing = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let engine = try Engine(resources: missing, tun: false, binary: binary)
        defer { engine.stop() }
        let sources = [feed("Alpha")]
        _ = try engine.apply(Profile(sources: sources, rules: [], mode: .direct))
        XCTAssertThrowsError(try engine.apply(Profile(sources: sources, rules: [], mode: .bypass)))
        let rules = try XCTUnwrap(engine.query("/rules")["rules"] as? [[String: Any]])
        XCTAssertEqual(rules.count, 1)
        XCTAssertEqual(rules.first?["proxy"] as? String, "DIRECT")
    }

    func testUnreadableProviderContentsRollBackEvenOnSuccessfulPUT() throws {
        let fm = FileManager.default
        let sandbox = fm.temporaryDirectory.appending(path: UUID().uuidString)
        try fm.createDirectory(at: sandbox, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: sandbox) }
        let rules = sandbox.appending(path: "rules")
        try fm.copyItem(at: resources.appending(path: "rules"), to: rules)
        try Data("invalid mrs".utf8).write(to: rules.appending(path: "cn-domain.mrs"))
        let engine = try Engine(resources: sandbox, tun: false, binary: binary)
        defer { engine.stop() }
        let sources = [feed("Alpha")]
        _ = try engine.apply(Profile(sources: sources, rules: [], selection: "Beta", mode: .direct))
        XCTAssertThrowsError(try engine.apply(Profile(sources: sources, rules: [], mode: .bypass))) { error in
            XCTAssertTrue(error.localizedDescription.contains("cn-domain"), error.localizedDescription)
        }
        XCTAssertTrue(engine.running)
        XCTAssertEqual(try engine.query("/proxies/PROXY")["now"] as? String, "Beta")
        let previous = try XCTUnwrap(engine.query("/rules")["rules"] as? [[String: Any]])
        XCTAssertEqual(previous.count, 1)
        XCTAssertEqual(previous.first?["proxy"] as? String, "DIRECT")
    }

    func testTunnelConfigWithoutStartingTunnel() throws {
        let fm = FileManager.default
        let directory = fm.temporaryDirectory.appending(path: UUID().uuidString)
        let version = UUID()
        let folder = directory.appending(path: version.uuidString)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: directory) }
        let rules = resources.appending(path: "rules")
        let profile = Profile(sources: [feed("Alpha")], rules: [
            try RoutingRule("2001:db8::1", decision: .direct),
            try RoutingRule("203.0.113.122", decision: .proxy)
        ])
        try profile.sources[0].write(to: folder.appending(path: "feed-0.txt"))
        let data = try profile.config(socket: directory.appending(path: "api.sock").path,
                                      tun: true, version: version, rulesDirectory: rules)
        let config = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let providers = try XCTUnwrap(config["rule-providers"] as? [String: [String: String]])
        XCTAssertEqual(providers, Routing.providers(in: rules))
        let tunnel = try XCTUnwrap(config["tun"] as? [String: Any])
        XCTAssertEqual(tunnel["enable"] as? Bool, true)
        XCTAssertEqual(tunnel["auto-route"] as? Bool, true)
        XCTAssertEqual(config["allow-lan"] as? Bool, false)
        for key in ["port", "mixed-port", "socks-port", "external-controller"] {
            XCTAssertNil(config[key], key)
        }
        let file = folder.appending(path: "config.json")
        try data.write(to: file)
        let process = Process()
        process.executableURL = binary
        process.currentDirectoryURL = directory
        let paths = Routing.providerFiles(in: rules).values.map(\.path).joined(separator: ":")
        process.environment = ["HOME": directory.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "SAFE_PATHS": paths]
        process.arguments = ["-t", "-d", directory.path, "-f", file.path]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }
}
